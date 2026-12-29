using Inventory_Shipment.Model.Common;
using Inventory_Shipment.Model.DTOs.Documents;
using Inventory_Shipment.Model.DTOs.Inventory;

namespace Inventory_Shipment.Service.Interfaces;

/// <summary>
/// Inventory In / Out and BIVAC Out documents.
///
/// THE PERMISSION CHECK LIVES HERE, NOT ON THE CONTROLLER, and that is the one departure from the
/// house pattern. One controller serves every inventory document kind, and which permission applies depends
/// on the document's TYPE — inventory.stockin.*, inventory.stockout.* or inventory.bivacout.* — which for an existing document
/// is only known after reading it. [HasPermission] is evaluated before the action runs and cannot ask
/// that question, so the check is made where the answer exists, and returns Forbidden the same way.
/// </summary>
public interface IStockDocumentService
{
    Task<Result<IReadOnlyList<DocumentTypeDto>>> GetDocumentTypesAsync(CancellationToken cancellationToken = default);

    /// <summary>The configuration page's save: wording, numbering, pricing and behaviour of one document type.</summary>
    Task<Result<DocumentTypeDto>> UpdateDocumentTypeAsync(
        int id, UpdateDocumentTypeRequest request, int userId, CancellationToken cancellationToken = default);

    /// <summary>Posts each id in its own call; one refusal does not stop the others. Results keep the input order.</summary>
    Task<BulkActionResult> BulkPostAsync(
        IReadOnlyList<int> ids, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    /// <summary>Deletes each draft in its own call; a posted document among the ids is a NOT_DRAFT failure for that id alone.</summary>
    Task<BulkActionResult> BulkDeleteAsync(
        IReadOnlyList<int> ids, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    /// <summary>
    /// ONE document holding every imported line, each in the warehouse it names, or one document per warehouse when
    /// the request asks to split; each posted at once when asked, on its own.
    /// </summary>
    Task<Result<ImportCreateResult>> ImportCreateAsync(
        ImportCreateStockDocumentsRequest request, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default);

    Task<Result<IReadOnlyList<StockReasonDto>>> GetStockReasonsAsync(short? direction, CancellationToken cancellationToken = default);

    Task<Result<decimal>> GetOnHandAsync(int itemId, int warehouseId, CancellationToken cancellationToken = default);

    /// <summary>
    /// (124) What each line's pieces would cost first in first out, as the stock stands now: the BIVAC Out page's proposal.
    /// The cost comes empty for a reader without View item costs; the pieces left and their date do not.
    /// </summary>
    Task<Result<IReadOnlyList<FifoCostLineDto>>> FifoCostsAsync(
        FifoCostsRequest request, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    Task<Result<PagedResult<StockDocumentListDto>>> SearchAsync(
        StockDocumentQuery query, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    /// <summary>(92) <paramref name="userId"/>: the reader, for the document's WarehouseAccessRefusal.</summary>
    Task<Result<StockDocumentDto>> GetAsync(
        int id, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    /// <summary>Creates a draft (<paramref name="id"/> null) or replaces one.</summary>
    Task<Result<StockDocumentDto>> SaveDraftAsync(
        int? id, SaveStockDocumentRequest request, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default);

    Task<Result<StockDocumentDto>> PostAsync(
        int id, string? rowVersion, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default);

    Task<Result<StockDocumentDto>> CancelAsync(
        int id, CancelStockDocumentRequest request, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default);

    Task<Result> DeleteAsync(
        int id, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    /// <summary>The document as a workbook: a header block, the lines, and the totals.</summary>
    Task<Result<(byte[] Content, string FileName)>> ExportAsync(
        int id, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    Task<Result<int>> AddFileAsync(
        int id, string fileName, string contentType, byte[] content, DocumentFileFields fields, int userId,
        IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    /// <summary>The files with their type, date and note, newest first; one type when asked.</summary>
    Task<Result<IReadOnlyList<DocumentFileDto>>> ListFilesAsync(
        int id, int? attachmentTypeId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    /// <summary>
    /// The name, type, date and note of a file and, when content is given, its bytes (the upload's permission and
    /// checks); the file as it now stands.
    /// </summary>
    Task<Result<DocumentFileDto>> UpdateFileAsync(
        int id, int fileId, DocumentFileEdit edit, int userId, IReadOnlySet<string> permissions,
        CancellationToken cancellationToken = default);

    Task<Result<Repository.Interfaces.StockDocumentFileContent>> GetFileAsync(
        int id, int fileId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);

    Task<Result> DeleteFileAsync(
        int id, int fileId, int userId, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default);
}
