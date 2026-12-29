using ClosedXML.Excel;
using Inventory_Shipment.Model.Common;
using Inventory_Shipment.Model.DTOs.Documents;
using Inventory_Shipment.Model.DTOs.Inventory;
using Inventory_Shipment.Model.Security;
using Inventory_Shipment.Repository.Database;
using Inventory_Shipment.Repository.Exceptions;
using Inventory_Shipment.Repository.Interfaces;
using Inventory_Shipment.Service.Documents;
using Inventory_Shipment.Service.Interfaces;
using Inventory_Shipment.Service.Security;
using Microsoft.Extensions.Logging;

namespace Inventory_Shipment.Service.Implementations;

public sealed class StockDocumentService : IStockDocumentService
{
    private const string NotFoundMessage = "Document not found.";
    private const string ForbiddenMessage = "You do not have permission for this action.";

    /// <summary>What a caller is trying to do, which is what decides WHICH permission is looked for.</summary>
    private enum DocumentAction
    {
        View,
        Create,
        Post,
        Cancel,
        Delete,
    }

    private readonly IStockDocumentRepository _documents;
    private readonly IWarehouseRepository _warehouses;
    private readonly IWarehouseAccessService _access;
    private readonly IUserRepository _users;
    private readonly ILogger<StockDocumentService> _logger;

    public StockDocumentService(
        IStockDocumentRepository documents, IWarehouseRepository warehouses, IWarehouseAccessService access,
        IUserRepository users, ILogger<StockDocumentService> logger)
    {
        _documents = documents;
        _warehouses = warehouses;
        _access = access;
        _users = users;
        _logger = logger;
    }

    /* ── configuration and lookups: readable by any signed-in user ────────────────────────────── */

    public async Task<Result<IReadOnlyList<DocumentTypeDto>>> GetDocumentTypesAsync(CancellationToken cancellationToken = default)
        => Result<IReadOnlyList<DocumentTypeDto>>.Success(await _documents.GetDocumentTypesAsync(cancellationToken));

    public async Task<Result<IReadOnlyList<StockReasonDto>>> GetStockReasonsAsync(
        short? direction, CancellationToken cancellationToken = default)
        => Result<IReadOnlyList<StockReasonDto>>.Success(await _documents.GetStockReasonsAsync(direction, cancellationToken));

    public async Task<Result<decimal>> GetOnHandAsync(int itemId, int warehouseId, CancellationToken cancellationToken = default)
        => Result<decimal>.Success(await _documents.GetOnHandAsync(itemId, warehouseId, cancellationToken));

    /* ── reading ──────────────────────────────────────────────────────────────────────────────── */

    public async Task<Result<IReadOnlyList<FifoCostLineDto>>> FifoCostsAsync(
        FifoCostsRequest request, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        if (request.Lines.Count == 0)
        {
            return Result<IReadOnlyList<FifoCostLineDto>>.Success([]);
        }

        var rows = await _documents.FifoCostsAsync(request.Lines, cancellationToken);
        permissions = await ItemCosts.ConfirmedAsync(permissions, userId, _users, cancellationToken);
        if (!ItemCosts.Sees(permissions))
        {
            foreach (var row in rows)
            {
                row.UnitCostBase = null;
            }
        }

        return Result<IReadOnlyList<FifoCostLineDto>>.Success(rows);
    }

    public async Task<Result<PagedResult<StockDocumentListDto>>> SearchAsync(
        StockDocumentQuery query, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        if (!StockDocumentTypes.IsKnown(query.DocumentTypeCode))
        {
            return Result<PagedResult<StockDocumentListDto>>.Failure(
                ErrorType.Validation, StockDocumentTypes.UnknownCodeMessage, "VALIDATION");
        }

        if (!Allows(permissions, query.DocumentTypeCode!, DocumentAction.View))
        {
            return Result<PagedResult<StockDocumentListDto>>.Failure(ErrorType.Forbidden, ForbiddenMessage, "FORBIDDEN");
        }

        // (94) A list is never sorted by a figure the reader may not see: the order would reveal it.
        var seesCosts = ItemCosts.Sees(permissions);
        if (!seesCosts && string.Equals(query.SortBy, "TotalCost", StringComparison.OrdinalIgnoreCase))
        {
            query.SortBy = "DocumentDate";
        }

        var (items, totalCount) = await _documents.SearchAsync(query, cancellationToken);

        return Result<PagedResult<StockDocumentListDto>>.Success(new PagedResult<StockDocumentListDto>
        {
            Items = seesCosts ? items : items.Select(r => ItemCosts.Strip(r)).ToList(),
            Page = query.Page,
            PageSize = query.PageSize,
            TotalCount = totalCount,
        });
    }

    /// <summary>
    /// One document, as the page reads it to edit it: (94) its costs follow the token CONFIRMED by the database
    /// (ItemCosts.ConfirmedAsync), so a page never holds a draft stripped by a token older than the reader's permission.
    /// </summary>
    public async Task<Result<StockDocumentDto>> GetAsync(
        int id, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
        => await WithAccessAsync(
            await ReadAsync(id, await ItemCosts.ConfirmedAsync(permissions, userId, _users, cancellationToken), DocumentAction.View, cancellationToken),
            userId, cancellationToken);

    /* ── writing ──────────────────────────────────────────────────────────────────────────────── */

    public async Task<Result<StockDocumentDto>> SaveDraftAsync(
        int? id, SaveStockDocumentRequest request, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default)
    {
        if (!StockDocumentTypes.IsKnown(request.DocumentTypeCode))
        {
            return Failure(StockDocumentTypes.UnknownCodeMessage, ErrorType.Validation, "VALIDATION");
        }

        if (!Allows(permissions, request.DocumentTypeCode, DocumentAction.Create))
        {
            return Failure(ForbiddenMessage, ErrorType.Forbidden, "FORBIDDEN");
        }

        /* AN EXISTING DOCUMENT IS CHECKED AGAINST ITS OWN TYPE AS WELL. Without this, somebody holding
           only stockin.create could aim a PUT carrying documentTypeCode INV_IN at an INV_OUT document
           and pass the check above. The procedure would refuse to change the type, but the request
           should never get that far. */
        StockDocumentDto? existing = null;
        if (id is { } existingId)
        {
            existing = await _documents.GetAsync(existingId, cancellationToken);
            if (existing is null)
            {
                return Failure(NotFoundMessage, ErrorType.NotFound, "NOT_FOUND");
            }

            if (!Allows(permissions, existing.DocumentTypeCode, DocumentAction.Create))
            {
                return Failure(ForbiddenMessage, ErrorType.Forbidden, "FORBIDDEN");
            }
        }

        /* (92) A WAREHOUSE THE EDITOR NAMES MUST BE THEIRS. A line already on the stored draft in one that is not may
           stay as it is, or move to one of theirs (A8: an administrator's draft can still be corrected line by line);
           nothing may be added, changed or dropped there, and posting it is refused until it is changed. */
        var refusal = await _access.DraftRefusalAsync(
            userId, DraftOf(request),
            existing is null ? null : () => Task.FromResult<WarehouseDraft?>(DraftOf(existing)), cancellationToken);
        if (refusal is not null)
        {
            return WarehouseAccess.Failure<StockDocumentDto>(refusal);
        }

        /* (94) Who prices an Inventory In's lines: after the access check, before the save, on the stored draft read above.
           Whether the reader may see item costs is asked of the database when the token says not (a token older than the
           permission would drop a viewer's costs), and the answer below follows the same reading. */
        permissions = await ItemCosts.ConfirmedAsync(permissions, userId, _users, cancellationToken);
        if (string.Equals(request.DocumentTypeCode, StockDocumentTypes.In, StringComparison.OrdinalIgnoreCase))
        {
            ApplyLineCosts(request, existing, ItemCosts.Sees(permissions), await PriceEditableAsync(request.DocumentTypeCode, cancellationToken));
        }
        else
        {
            ApplyOutLineCosts(request, existing, ItemCosts.Sees(permissions));
        }

        int savedId;
        try
        {
            savedId = await _documents.SaveAsync(request, id, userId, cancellationToken);
        }
        catch (BusinessRuleException ex)
        {
            return Failure(ex);
        }

        _logger.LogInformation("Stock document {DocumentId} ({TypeCode}) saved by user {UserId}",
            savedId, request.DocumentTypeCode, userId);

        return await WithAccessAsync(await ReadAsync(savedId, permissions, DocumentAction.View, cancellationToken), userId, cancellationToken);
    }

    public async Task<Result<StockDocumentDto>> PostAsync(
        int id, string? rowVersion, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default)
        => await ChangeAsync(id, permissions, DocumentAction.Post, cancellationToken,
            (documentId, version) => _documents.PostAsync(documentId, version, userId, cancellationToken),
            rowVersion, userId, "posted");

    public async Task<Result<StockDocumentDto>> CancelAsync(
        int id, CancelStockDocumentRequest request, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default)
        => await ChangeAsync(id, permissions, DocumentAction.Cancel, cancellationToken,
            (documentId, version) => _documents.CancelAsync(documentId, request.Reason, version, userId, cancellationToken),
            request.RowVersion, userId, "cancelled");

    public async Task<Result<DocumentTypeDto>> UpdateDocumentTypeAsync(
        int id, UpdateDocumentTypeRequest request, int userId, CancellationToken cancellationToken = default)
    {
        try
        {
            await _documents.UpdateDocumentTypeAsync(id, request, ToRowVersion(request.RowVersion), userId, cancellationToken);
        }
        catch (BusinessRuleException ex)
        {
            var failure = Describe(ex);
            return Result<DocumentTypeDto>.Failure(failure.Type, failure.Message, failure.Code);
        }

        _logger.LogInformation("Document type {DocumentTypeId} configured by user {UserId}", id, userId);

        // Re-read: the procedure trims, defaults and stamps a new row version, and the page needs all three.
        var types = await _documents.GetDocumentTypesAsync(cancellationToken);
        var type = types.FirstOrDefault(t => t.Id == id);
        return type is null
            ? Result<DocumentTypeDto>.Failure(ErrorType.NotFound, "Document type not found.", "NOT_FOUND")
            : Result<DocumentTypeDto>.Success(type);
    }

    public Task<BulkActionResult> BulkPostAsync(
        IReadOnlyList<int> ids, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
        => BulkDocumentActions.RunAsync(ids, async id =>
        {
            var posted = await PostAsync(id, null, userId, permissions, cancellationToken);
            return posted.IsSuccess && posted.Value is not null
                ? Result<string?>.Success(posted.Value.DocumentNumber)
                : Result<string?>.Failure(posted.ErrorType, posted.Error ?? string.Empty, posted.Code ?? "ERROR");
        });

    public Task<BulkActionResult> BulkDeleteAsync(
        IReadOnlyList<int> ids, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
        => BulkDocumentActions.RunAsync(ids, async id =>
        {
            var deleted = await DeleteAsync(id, userId, permissions, cancellationToken);
            return deleted.IsSuccess
                ? Result<string?>.Success(null)
                : Result<string?>.Failure(deleted.ErrorType, deleted.Error ?? string.Empty, deleted.Code ?? "ERROR");
        });

    /// <summary>
    /// The imported file's lines, saved as ONE document whatever warehouses they name, or as one
    /// document per warehouse when the user asked for it (<see cref="ImportCreateStockDocumentsRequest.SplitByWarehouse"/>).
    ///
    /// THE WAREHOUSE IS A LINE'S. By default a file naming several becomes one document whose rows each
    /// keep the warehouse the file gave them, and the header's warehouse is left for the database to
    /// take from the first line. Split, every warehouse gets its own document, with that warehouse on
    /// the header and the lines numbered from 1 — each made exactly as the single document would be,
    /// with the same header values, and posted on its own.
    ///
    /// A REFUSAL IS ONE DOCUMENT'S, NEVER THE FILE'S. A refused posting leaves that draft in place and
    /// is reported in Failed (the lines cost somebody a file and are worth keeping); a document that
    /// cannot be created at all is reported in Failed too — with its warehouse when split, and then the
    /// others still go in, even after an unexpected error (<see cref="ImportCreateParts.UnexpectedFailureAsync"/>).
    /// </summary>
    public async Task<Result<ImportCreateResult>> ImportCreateAsync(
        ImportCreateStockDocumentsRequest request, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default)
    {
        if (!StockDocumentTypes.IsKnown(request.DocumentTypeCode))
        {
            return Result<ImportCreateResult>.Failure(ErrorType.Validation, StockDocumentTypes.UnknownCodeMessage, "VALIDATION");
        }

        if (!Allows(permissions, request.DocumentTypeCode, DocumentAction.Create)
            || (request.PostImmediately && !Allows(permissions, request.DocumentTypeCode, DocumentAction.Post)))
        {
            return Result<ImportCreateResult>.Failure(ErrorType.Forbidden, ForbiddenMessage, "FORBIDDEN");
        }

        if (request.Lines.Count == 0)
        {
            return Result<ImportCreateResult>.Failure(ErrorType.Validation, "The file has no lines to import.", "NO_LINES");
        }

        var isIn = string.Equals(request.DocumentTypeCode, StockDocumentTypes.In, StringComparison.OrdinalIgnoreCase);
        var documents = new List<ImportCreateDocument>();
        var failed = new List<ImportCreateFailure>();
        var posted = 0;

        foreach (var lines in ImportCreateParts.Of(request.Lines, request.SplitByWarehouse))
        {
            var warehouseCount = lines.Select(line => line.WarehouseId).Distinct().Count();
            // SPLIT, THE PART IS ONE WAREHOUSE'S and its header names it. Otherwise null: the header warehouse
            // is only a label, and the database takes the first line's.
            int? partWarehouseId = request.SplitByWarehouse ? lines[0].WarehouseId : null;

            var draft = new SaveStockDocumentRequest
            {
                DocumentTypeCode = request.DocumentTypeCode,
                DocumentDate = request.DocumentDate,
                BranchId = request.BranchId,
                WarehouseId = partWarehouseId,
                ReasonId = request.ReasonId,
                ReferenceNo = request.ReferenceNo,
                Notes = request.Notes,
                Lines = lines.Select((line, index) => new SaveStockDocumentLineRequest
                {
                    LineNo = index + 1,
                    ItemId = line.ItemId,
                    ItemUnitId = line.ItemUnitId,
                    // THE ROW'S OWN WAREHOUSE, the one the file named on that row.
                    WarehouseId = line.WarehouseId,
                    ExpiryDate = line.ExpiryDate,
                    Quantity = line.Quantity,
                    // The file's price column is the unit cost on an In (null when the row has none: the database then
                    // takes the item's last cost, script 94; a typed 0 stays 0); an Out takes the average and ignores it.
                    // For a reader without View item costs SaveDraftAsync drops it.
                    UnitCost = isIn ? line.UnitPrice : null,
                    Notes = line.Notes,
                }).ToList(),
            };

            StockDocumentDto? document = null;
            try
            {
                var saved = await SaveDraftAsync(null, draft, userId, permissions, cancellationToken);
                if (saved.IsFailure || saved.Value is null)
                {
                    failed.Add(new ImportCreateFailure
                    {
                        WarehouseId = partWarehouseId,
                        WarehouseName = partWarehouseId is int warehouseId
                            ? await ImportCreateParts.WarehouseNameAsync(_warehouses, warehouseId, _logger, cancellationToken)
                            : null,
                        Code = saved.Code ?? "ERROR",
                        Message = saved.Error ?? "The document could not be created.",
                    });
                    continue;
                }

                document = saved.Value;
                if (request.PostImmediately)
                {
                    var result = await PostAsync(document.Id, null, userId, permissions, cancellationToken);
                    if (result.IsSuccess && result.Value is not null)
                    {
                        document = result.Value;
                        posted++;
                    }
                    else
                    {
                        failed.Add(new ImportCreateFailure
                        {
                            WarehouseId = document.WarehouseId,
                            WarehouseName = document.WarehouseName,
                            Code = result.Code ?? "ERROR",
                            Message = result.Error ?? "The document could not be posted.",
                        });
                    }
                }
            }
            catch (Exception ex) when (request.SplitByWarehouse && ex is not OperationCanceledException)
            {
                // SPLIT ONLY: the documents of the warehouses before this one are committed, perhaps posted, and
                // must stay in the result. Unsplit there is nothing before it, and the error goes up as it always
                // has. A draft saved before the error is still listed, for the page to open.
                failed.Add(await ImportCreateParts.UnexpectedFailureAsync(
                    ex, "document", _warehouses, lines[0].WarehouseId, document?.Id, _logger, cancellationToken));
                if (document is null)
                {
                    continue;
                }
            }

            documents.Add(new ImportCreateDocument
            {
                Id = document.Id,
                DocumentNumber = document.DocumentNumber,
                WarehouseId = document.WarehouseId,
                WarehouseName = document.WarehouseName,
                WarehouseCount = warehouseCount,
                LineCount = document.Lines.Count,
                Status = document.Status,
            });
        }

        _logger.LogInformation(
            "Import created {Created} {TypeCode} document(s) from {Lines} line(s) for user {UserId} (one per warehouse: {Split}): {Posted} posted, {Failed} refused",
            documents.Count, request.DocumentTypeCode, request.Lines.Count, userId, request.SplitByWarehouse, posted, failed.Count);

        return Result<ImportCreateResult>.Success(new ImportCreateResult
        {
            Documents = documents,
            Created = documents.Count,
            Posted = posted,
            Failed = failed,
        });
    }

    public async Task<Result> DeleteAsync(
        int id, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        var found = await ReadAsync(id, permissions, DocumentAction.Delete, cancellationToken);
        if (found.IsFailure)
        {
            return found;
        }

        // (92) Deleting a draft needs every warehouse on it: the Inventory Out an administrator prepared is not a restricted user's to throw away.
        if (await _access.RefusalAsync(userId, WarehousesOf(found.Value!), cancellationToken: cancellationToken) is { } refusal)
        {
            return WarehouseAccess.Failure(refusal);
        }

        try
        {
            await _documents.DeleteAsync(id, userId, cancellationToken);
        }
        catch (BusinessRuleException ex)
        {
            var failure = Describe(ex);
            return Result.Failure(failure.Type, failure.Message, failure.Code);
        }

        _logger.LogInformation("Stock document {DocumentId} deleted by user {UserId}", id, userId);
        return Result.Success();
    }

    /* ── attachments ──────────────────────────────────────────────────────────────────────────── */

    public async Task<Result<int>> AddFileAsync(
        int id, string fileName, string contentType, byte[] content, DocumentFileFields fields, int userId,
        IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        // CREATE RATHER THAN VIEW. An attachment is evidence for the document — a delivery note, a
        // count sheet — so adding one is changing it, even on a posted document where nothing else can.
        var found = await ReadAsync(id, permissions, DocumentAction.Create, cancellationToken);
        if (found.IsFailure)
        {
            return Result<int>.Failure(found.ErrorType, found.Error ?? NotFoundMessage, found.Code ?? "NOT_FOUND");
        }

        try
        {
            var fileId = await _documents.AddFileAsync(id, fileName, contentType, content, fields, userId, cancellationToken);
            return Result<int>.Success(fileId);
        }
        catch (BusinessRuleException ex)
        {
            var failure = Describe(ex);
            return Result<int>.Failure(failure.Type, failure.Message, failure.Code);
        }
    }

    public async Task<Result<IReadOnlyList<DocumentFileDto>>> ListFilesAsync(
        int id, int? attachmentTypeId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        var found = await ReadAsync(id, permissions, DocumentAction.View, cancellationToken);
        if (found.IsFailure)
        {
            return Result<IReadOnlyList<DocumentFileDto>>.Failure(
                found.ErrorType, found.Error ?? NotFoundMessage, found.Code ?? "NOT_FOUND");
        }

        return Result<IReadOnlyList<DocumentFileDto>>.Success(
            await _documents.ListFilesAsync(id, attachmentTypeId, cancellationToken: cancellationToken));
    }

    public async Task<Result<DocumentFileDto>> UpdateFileAsync(
        int id, int fileId, DocumentFileEdit edit, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default)
    {
        // CREATE, as for the upload: the name, type and content of a file are part of the evidence.
        var found = await ReadAsync(id, permissions, DocumentAction.Create, cancellationToken);
        if (found.IsFailure)
        {
            return Result<DocumentFileDto>.Failure(found.ErrorType, found.Error ?? NotFoundMessage, found.Code ?? "NOT_FOUND");
        }

        if ((await _documents.ListFilesAsync(id, fileId: fileId, cancellationToken: cancellationToken)).Count == 0)
        {
            return Result<DocumentFileDto>.Failure(ErrorType.NotFound, "File not found.", "NOT_FOUND");
        }

        try
        {
            var file = await _documents.UpdateFileAsync(fileId, edit, userId, cancellationToken);
            return file is null
                ? Result<DocumentFileDto>.Failure(ErrorType.NotFound, "File not found.", "NOT_FOUND")
                : Result<DocumentFileDto>.Success(file);
        }
        catch (BusinessRuleException ex)
        {
            var failure = Describe(ex);
            return Result<DocumentFileDto>.Failure(failure.Type, failure.Message, failure.Code);
        }
    }

    public async Task<Result<StockDocumentFileContent>> GetFileAsync(
        int id, int fileId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        var found = await ReadAsync(id, permissions, DocumentAction.View, cancellationToken);
        if (found.IsFailure)
        {
            return Result<StockDocumentFileContent>.Failure(
                found.ErrorType, found.Error ?? NotFoundMessage, found.Code ?? "NOT_FOUND");
        }

        var file = await _documents.GetFileAsync(fileId, cancellationToken);

        // CHECKED AGAINST THE DOCUMENT IN THE ROUTE, not taken on trust. File ids are sequential
        // across every document, so without this any reader of one document could fetch the
        // attachments of every other by counting.
        return file is null || file.DocumentId != id
            ? Result<StockDocumentFileContent>.Failure(ErrorType.NotFound, "File not found.", "NOT_FOUND")
            : Result<StockDocumentFileContent>.Success(file);
    }

    public async Task<Result> DeleteFileAsync(
        int id, int fileId, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        var found = await ReadAsync(id, permissions, DocumentAction.Create, cancellationToken);
        if (found.IsFailure)
        {
            return found;
        }

        var file = await _documents.GetFileAsync(fileId, cancellationToken);
        if (file is null || file.DocumentId != id)
        {
            return Result.Failure(ErrorType.NotFound, "File not found.", "NOT_FOUND");
        }

        try
        {
            await _documents.DeleteFileAsync(fileId, userId, cancellationToken);
            return Result.Success();
        }
        catch (BusinessRuleException ex)
        {
            var failure = Describe(ex);
            return Result.Failure(failure.Type, failure.Message, failure.Code);
        }
    }

    /* ── export ───────────────────────────────────────────────────────────────────────────────── */

    public async Task<Result<(byte[] Content, string FileName)>> ExportAsync(
        int id, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        var found = await ReadAsync(id, permissions, DocumentAction.View, cancellationToken);
        if (found.IsFailure)
        {
            return Result<(byte[], string)>.Failure(
                found.ErrorType, found.Error ?? NotFoundMessage, found.Code ?? "NOT_FOUND");
        }

        var document = found.Value!;
        var name = string.IsNullOrWhiteSpace(document.DocumentNumber)
            ? $"{document.DocumentTypeCode}-draft-{document.Id}"
            : document.DocumentNumber;

        return Result<(byte[], string)>.Success((BuildWorkbook(document, ItemCosts.Sees(permissions)), $"{name}.xlsx"));
    }

    /// <summary>
    /// The document as somebody would file it: what it is at the top, the lines in the middle, the
    /// totals at the bottom.
    ///
    /// IT IS THE DOCUMENT, NOT A DATA DUMP. The header block is the reason a printed copy is worth
    /// anything — a list of item codes with no branch, date or reference on it cannot be checked
    /// against anything.
    ///
    /// (94) WITHOUT VIEW ITEM COSTS THE COST COLUMNS ARE LEFT OUT, not blank: a blank column would still name the figure.
    /// With it the workbook is the one it always was, cell by cell.
    /// </summary>
    private static byte[] BuildWorkbook(StockDocumentDto document, bool includeCosts)
    {
        using var workbook = new XLWorkbook();
        var sheet = workbook.AddWorksheet(document.DocumentTypeName);

        sheet.Cell(1, 1).Value = document.DocumentTypeName;
        sheet.Cell(1, 1).Style.Font.Bold = true;
        sheet.Cell(1, 1).Style.Font.FontSize = 14;

        var header = new (string Label, string Value)[]
        {
            ("Document No.", document.DocumentNumber ?? "DRAFT"),
            ("Date", document.DocumentDate.ToString("dd/MM/yyyy")),
            ("Status", document.Status),
            ("Branch", $"{document.BranchCode} - {document.BranchName}"),
            ("Warehouse", $"{document.WarehouseCode} - {document.WarehouseName}"),
            ("Reason", document.ReasonName ?? string.Empty),
            ("Reference", document.ReferenceNo ?? string.Empty),
            ("Currency", document.CurrencyCode),
            ("Notes", document.Notes ?? string.Empty),
        };

        var row = 3;
        foreach (var (label, value) in header)
        {
            sheet.Cell(row, 1).Value = label;
            sheet.Cell(row, 1).Style.Font.Bold = true;
            sheet.Cell(row, 2).Value = value;
            row++;
        }

        row++;
        // "Total Cost" rather than "Amount", so the download and the Document Details grid it came
        // from call the same figure the same thing.
        string[] columns = includeCosts
            ? ["#", "Item Code", "Item Name", "Unit", "Warehouse", "Qty", "Unit Cost", "Total Cost", "Notes"]
            : ["#", "Item Code", "Item Name", "Unit", "Warehouse", "Qty", "Notes"];
        for (var i = 0; i < columns.Length; i++)
        {
            sheet.Cell(row, i + 1).Value = columns[i];
        }

        var headerRange = sheet.Range(row, 1, row, columns.Length);
        headerRange.Style.Font.Bold = true;
        headerRange.Style.Fill.BackgroundColor = XLColor.FromArgb(0xE8, 0xEE, 0xF7);
        headerRange.Style.Border.BottomBorder = XLBorderStyleValues.Thin;

        var firstLineRow = row + 1;
        foreach (var line in document.Lines)
        {
            row++;
            sheet.Cell(row, 1).Value = line.LineNo;
            sheet.Cell(row, 2).Value = line.ItemCode;
            sheet.Cell(row, 3).Value = line.ItemName;
            sheet.Cell(row, 4).Value = line.PackingFormula > 1
                ? $"{line.UnitTypeName} (x{line.PackingFormula})"
                : line.UnitTypeName;
            sheet.Cell(row, 5).Value = line.WarehouseCode;
            sheet.Cell(row, 6).Value = line.Quantity;
            if (includeCosts)
            {
                sheet.Cell(row, 7).Value = Num(line.UnitCost);
                sheet.Cell(row, 8).Value = Num(line.LineTotal);
            }

            sheet.Cell(row, includeCosts ? 9 : 7).Value = line.Notes ?? string.Empty;
        }

        if (includeCosts && document.Lines.Count > 0)
        {
            sheet.Range(firstLineRow, 7, row, 8).Style.NumberFormat.Format = "#,##0.00";
        }

        // Shifted one column left with the table, so the totals keep their place against its right edge.
        row += 2;
        sheet.Cell(row, 5).Value = "Total Items";
        sheet.Cell(row, 6).Value = document.TotalItems;
        sheet.Cell(row + 1, 5).Value = "Total Quantity";
        sheet.Cell(row + 1, 6).Value = document.TotalQuantity;
        if (includeCosts)
        {
            sheet.Cell(row + 2, 5).Value = $"Total Cost ({document.CurrencyCode})";
            sheet.Cell(row + 2, 6).Value = Num(document.TotalCost);
            sheet.Cell(row + 2, 6).Style.NumberFormat.Format = "#,##0.00";
        }

        sheet.Range(row, 5, row + (includeCosts ? 2 : 1), 5).Style.Font.Bold = true;

        sheet.Columns().AdjustToContents();
        sheet.Column(3).Width = 40;
        sheet.Column(includeCosts ? 10 : 7).Width = 30;

        using var stream = new MemoryStream();
        workbook.SaveAs(stream);
        return stream.ToArray();
    }

    /* ── the shared shapes ────────────────────────────────────────────────────────────────────── */

    /// <summary>
    /// Reads a document and checks that this caller may do <paramref name="action"/> to a document of
    /// ITS type. Every entry point goes through here, so "which permission" is answered once.
    /// </summary>
    private async Task<Result<StockDocumentDto>> ReadAsync(
        int id, IReadOnlySet<string> permissions, DocumentAction action, CancellationToken cancellationToken)
    {
        var document = await _documents.GetAsync(id, cancellationToken);
        if (document is null)
        {
            return Failure(NotFoundMessage, ErrorType.NotFound, "NOT_FOUND");
        }

        // (94) Every answer goes through here: the total and the lines' costs null without View item costs.
        return Allows(permissions, document.DocumentTypeCode, action)
            ? Result<StockDocumentDto>.Success(ItemCosts.Sees(permissions) ? document : ItemCosts.Strip(document))
            : Failure(ForbiddenMessage, ErrorType.Forbidden, "FORBIDDEN");
    }

    /// <summary>
    /// (94) WHO PRICES AN INVENTORY IN'S LINE. A type whose cost cannot be typed: the server, always (every line goes
    /// without a cost). A reader who may see item costs: a cost sent is stored as sent, 0 included. Otherwise - a reader
    /// who may not see item costs, whatever cost the request carries being dropped, or a viewer whose page sends none (it
    /// drew the line without its cost) - a line keeps the cost it was saved with when its id names a saved line of the
    /// same item and unit (a colleague priced it); any other line goes without one and usp_StockDocument_Save takes the
    /// item's last cost, else its average. An Out is priced at the average by the database whatever is sent.
    /// </summary>
    private static void ApplyLineCosts(SaveStockDocumentRequest request, StockDocumentDto? stored, bool seesCosts, bool priceEditable)
    {
        if (!string.Equals(request.DocumentTypeCode, StockDocumentTypes.In, StringComparison.OrdinalIgnoreCase))
        {
            return;
        }

        foreach (var line in request.Lines)
        {
            if (!priceEditable)
            {
                line.UnitCost = null;
                continue;
            }

            if (seesCosts && line.UnitCost is not null)
            {
                continue;
            }

            line.UnitCost = line.Id is { } id
                && stored?.Lines.FirstOrDefault(s => s.Id == id && s.ItemId == line.ItemId && s.ItemUnitId == line.ItemUnitId) is { } saved
                ? saved.UnitCost
                : null;
        }
    }

    /// <summary>
    /// (124) WHO PRICES AN OUT'S LINE: the database - the average, or for a BIVAC item the cost of its oldest pieces. The
    /// one cost a request may carry is a BIVAC Out line's TYPED cost (CostTyped true), and usp_StockDocument_Save takes any
    /// cost it is sent on such a line as typed, so every other line goes without one, whatever the page sent. A reader who
    /// may not see item costs types none: a line keeps a colleague's typed cost when its id names a saved line of the same
    /// item and unit whose cost was typed and the page sends it back as typed; any other line goes first in first out.
    /// </summary>
    private static void ApplyOutLineCosts(SaveStockDocumentRequest request, StockDocumentDto? stored, bool seesCosts)
    {
        foreach (var line in request.Lines)
        {
            if (line.CostTyped != true)
            {
                line.UnitCost = null;
                continue;
            }

            if (seesCosts && line.UnitCost is not null)
            {
                continue;
            }

            line.UnitCost = line.Id is { } id
                && stored?.Lines.FirstOrDefault(s => s.Id == id && s.ItemId == line.ItemId && s.ItemUnitId == line.ItemUnitId && s.CostTyped) is { } saved
                ? saved.UnitCost
                : null;
        }
    }

    /// <summary>(94) The type's "Price / cost editable" (Configuration › Document Types); a type not found keeps today's rule (editable).</summary>
    private async Task<bool> PriceEditableAsync(string documentTypeCode, CancellationToken cancellationToken)
    {
        var types = await _documents.GetDocumentTypesAsync(cancellationToken);
        return types.FirstOrDefault(t => string.Equals(t.Code, documentTypeCode, StringComparison.OrdinalIgnoreCase))?.PriceEditable ?? true;
    }

    /// <summary>A blank cell for a figure the document has none of (never for a reader who sees costs: the cells stay as they were).</summary>
    private static XLCellValue Num(decimal? value) => value is { } v ? v : Blank.Value;

    /// <summary>Post and Cancel differ only in which procedure runs and what the log line says.</summary>
    private async Task<Result<StockDocumentDto>> ChangeAsync(
        int id, IReadOnlySet<string> permissions, DocumentAction action, CancellationToken cancellationToken,
        Func<int, byte[]?, Task> change, string? rowVersion, int userId, string verb)
    {
        // (94) Read and answered with the permission the database confirms, as Get and Save: a token older than a grant
        // would strip the posted document the page had just shown with its costs.
        permissions = await ItemCosts.ConfirmedAsync(permissions, userId, _users, cancellationToken);
        var found = await ReadAsync(id, permissions, action, cancellationToken);
        if (found.IsFailure)
        {
            return found;
        }

        // (92) Posting and cancelling move stock in every warehouse of the stored document: each must be the user's
        // (the ledger trigger refuses the same rows; this says it before the procedure runs).
        if (await _access.RefusalAsync(userId, WarehousesOf(found.Value!), cancellationToken: cancellationToken) is { } refusal)
        {
            return WarehouseAccess.Failure<StockDocumentDto>(refusal);
        }

        try
        {
            await change(id, ToRowVersion(rowVersion));
        }
        catch (BusinessRuleException ex)
        {
            return Failure(ex);
        }

        _logger.LogInformation("Stock document {DocumentId} {Verb} by user {UserId}", id, verb, userId);

        // Re-read: posting assigns the number, writes the ledger and moves the status, and the client
        // needs all three. The document is the server's answer, not a patch of what was sent.
        return await WithAccessAsync(await ReadAsync(id, permissions, DocumentAction.View, cancellationToken), userId, cancellationToken);
    }

    /// <summary>
    /// (92) The document as this reader receives it: with the sentence that says why they may not post, cancel or delete
    /// it (every warehouse of its lines and header, no keep rule), null when they may - one primary-key seek for a reader
    /// with All warehouses.
    /// </summary>
    private async Task<Result<StockDocumentDto>> WithAccessAsync(
        Result<StockDocumentDto> read, int userId, CancellationToken cancellationToken)
    {
        if (read.Value is { } document)
        {
            document.WarehouseAccessRefusal = await _access.RefusalAsync(userId, WarehousesOf(document), cancellationToken: cancellationToken);
        }

        return read;
    }

    /// <summary>(92) Every warehouse a stored document moves stock in: its lines' and its header's.</summary>
    private static IEnumerable<int?> WarehousesOf(StockDocumentDto document)
        => document.Lines.Select(line => (int?)line.WarehouseId).Append(document.WarehouseId);

    /// <summary>(92) A request as the keep rule (A8) compares it: its header warehouse and each line's stock fields.</summary>
    private static WarehouseDraft DraftOf(SaveStockDocumentRequest request)
        => new(request.WarehouseId, (request.Lines ?? [])
            .Select(line => new WarehouseDraftLine(line.WarehouseId, line.ItemId, (line.ItemUnitId, line.Quantity, line.ExpiryDate)))
            .ToList());

    /// <summary>(92) The stored draft, the same way.</summary>
    private static WarehouseDraft DraftOf(StockDocumentDto document)
        => new(document.WarehouseId, document.Lines
            .Select(line => new WarehouseDraftLine(line.WarehouseId, line.ItemId,
                (line.ItemUnitId, line.Quantity, line.ExpiryDate is { } expiry ? DateOnly.FromDateTime(expiry) : (DateOnly?)null)))
            .ToList());

    /// <summary>
    /// Which permission code answers "may this caller do this to this kind of document".
    ///
    /// A DOCUMENT'S TYPE PICKS THE SET, the action picks the verb. Anything that is not one of the
    /// inventory types is refused rather than defaulted: this service is those types, and a Purchase
    /// document reaching it would be a routing mistake, not a permission question.
    /// </summary>
    private static bool Allows(IReadOnlySet<string> permissions, string documentTypeCode, DocumentAction action)
    {
        if (VerbsOf(documentTypeCode) is not { } verbs)
        {
            return false;
        }

        var code = action switch
        {
            DocumentAction.Create => verbs.Create,
            DocumentAction.Post => verbs.Post,
            DocumentAction.Cancel => verbs.Cancel,
            DocumentAction.Delete => verbs.Delete,
            _ => verbs.View,
        };

        return permissions.Contains(code);
    }

    /// <summary>The five permission codes of one inventory type; null for any other code.</summary>
    private static DocumentVerbs? VerbsOf(string? documentTypeCode) => documentTypeCode?.ToUpperInvariant() switch
    {
        StockDocumentTypes.In => new DocumentVerbs(
            Permissions.Inventory.StockInView, Permissions.Inventory.StockInCreate, Permissions.Inventory.StockInPost,
            Permissions.Inventory.StockInCancel, Permissions.Inventory.StockInDelete),
        StockDocumentTypes.Out => new DocumentVerbs(
            Permissions.Inventory.StockOutView, Permissions.Inventory.StockOutCreate, Permissions.Inventory.StockOutPost,
            Permissions.Inventory.StockOutCancel, Permissions.Inventory.StockOutDelete),
        StockDocumentTypes.BivacOut => new DocumentVerbs(
            Permissions.Inventory.BivacOutView, Permissions.Inventory.BivacOutCreate, Permissions.Inventory.BivacOutPost,
            Permissions.Inventory.BivacOutCancel, Permissions.Inventory.BivacOutDelete),
        _ => null,
    };

    private static Result<StockDocumentDto> Failure(string message, ErrorType type, string code)
        => Result<StockDocumentDto>.Failure(type, message, code);

    private static Result<StockDocumentDto> Failure(BusinessRuleException exception)
    {
        var failure = Describe(exception);
        return Result<StockDocumentDto>.Failure(failure.Type, failure.Message, failure.Code);
    }

    /// <summary>
    /// The procedures' THROWs, classified.
    ///
    /// THE MESSAGE IS ALWAYS THE PROCEDURE'S. "Line 3: Quantity must be at least 1", "Insufficient
    /// stock for TVS-AP160 in WH-001: available 3, required 5" — those sentences name the row and the
    /// numbers, and no house apology written here could be worth more. Only the CODE is added, so the
    /// client can react without reading English.
    /// </summary>
    private static RuleFailure Describe(BusinessRuleException exception) => exception.Number switch
    {
        // (92) The ledger trigger's refusal (or any other 50010): the user may not move stock in that warehouse.
        SqlErrors.WarehouseAccessDenied => new RuleFailure(ErrorType.Forbidden, exception.Message, WarehouseAccess.Code),
        SqlErrors.StockDocumentValidation => new RuleFailure(ErrorType.Validation, exception.Message, "VALIDATION"),
        SqlErrors.StockDocumentConcurrency => new RuleFailure(ErrorType.Conflict, exception.Message, "CONCURRENCY"),
        SqlErrors.StockDocumentNotDraft => new RuleFailure(ErrorType.Conflict, exception.Message, "NOT_DRAFT"),
        SqlErrors.StockDocumentNotFound => new RuleFailure(ErrorType.NotFound, exception.Message, "NOT_FOUND"),
        SqlErrors.StockDocumentInsufficientStock => new RuleFailure(ErrorType.Conflict, exception.Message, "INSUFFICIENT_STOCK"),
        SqlErrors.FifoPiecesTaken => new RuleFailure(ErrorType.Conflict, exception.Message, "PIECES_TAKEN"),   // (124)
        SqlErrors.StockDocumentMasterInactive => new RuleFailure(ErrorType.Validation, exception.Message, "MASTER_INACTIVE"),
        SqlErrors.StockDocumentNoLines => new RuleFailure(ErrorType.Validation, exception.Message, "NO_LINES"),
        SqlErrors.StockDocumentInvalidStatus => new RuleFailure(ErrorType.Conflict, exception.Message, "INVALID_STATUS"),
        SqlErrors.StockDocumentAttachmentType => new RuleFailure(ErrorType.Validation, exception.Message, "VALIDATION"),
        _ => new RuleFailure(ErrorType.Validation, exception.Message, "VALIDATION"),
    };

    private static byte[]? ToRowVersion(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return null;
        }

        return Convert.TryFromBase64String(value, new byte[8], out var written) && written == 8
            ? Convert.FromBase64String(value)
            : null;
    }

    private readonly record struct RuleFailure(ErrorType Type, string Message, string Code);

    private sealed record DocumentVerbs(string View, string Create, string Post, string Cancel, string Delete);
}
