using ClosedXML.Excel;
using Inventory_Shipment.Model.Common;
using Inventory_Shipment.Model.DTOs.Inventory;
using Inventory_Shipment.Model.DTOs.Sales;
using Inventory_Shipment.Model.Security;
using Inventory_Shipment.Repository.Interfaces;
using Inventory_Shipment.Service.Interfaces;

namespace Inventory_Shipment.Service.Implementations;

public sealed class CostingReportService : ICostingReportService
{
    private const string ForbiddenCode = "FORBIDDEN";

    private readonly ICostingReportRepository _reports;
    private readonly IWarehouseRepository _warehouses;
    private readonly IItemFamilyRepository _families;
    private readonly TimeProvider _clock;

    public CostingReportService(
        ICostingReportRepository reports, IWarehouseRepository warehouses, IItemFamilyRepository families, TimeProvider clock)
    {
        _reports = reports;
        _warehouses = warehouses;
        _families = families;
        _clock = clock;
    }

    private static Result<T> Forbidden<T>(string permission)
        => Result<T>.Failure(ErrorType.Forbidden, $"This action needs the {permission} permission.", ForbiddenCode);

    /* ── stock valuation ──────────────────────────────────────────────────────────────────────── */

    public async Task<Result<InventoryValuationResult>> ValuationAsync(
        InventoryValuationQuery query, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        if (!permissions.Contains(Permissions.Inventory.ValuationView))
        {
            return Forbidden<InventoryValuationResult>(Permissions.Inventory.ValuationView);
        }

        var basis = InventoryValuationCostBases.Normalize(query.CostBasis);
        if (basis is null)
        {
            return Result<InventoryValuationResult>.Failure(
                ErrorType.Validation, "Unknown cost: choose Average cost or Last cost.", "VALIDATION");
        }

        // TODAY OR LATER IS NOW: nothing is dated after today, and "now" reads the averages the system keeps instead of
        // replaying them. One day of tolerance for a reader east of UTC, as the documents' dates have.
        var today = DateOnly.FromDateTime(_clock.GetUtcNow().UtcDateTime);
        var asOf = query.AsOf is { } day && day < today ? day : (DateOnly?)null;
        if (query.AsOf is { } asked && asked > today.AddDays(1))
        {
            return Result<InventoryValuationResult>.Failure(
                ErrorType.Validation, "The date cannot be in the future.", "VALIDATION");
        }

        var (data, events) = await _reports.ValuationAsync(query.WarehouseId, query.FamilyId, query.IncludeBivac, asOf, cancellationToken);
        var averages = asOf is null ? null : ReplayAverages(events);
        var last = basis == InventoryValuationCostBases.Last;

        var rows = new List<InventoryValuationRowDto>(data.Count);
        foreach (var row in data)
        {
            // THE AVERAGE: the one the system keeps (now), or replayed to the day. A BIVAC item has no average to charge
            // at: its pieces left are worth what they cost (the ledger's value, first in first out).
            decimal value;
            decimal? unitCost;
            string source;
            DateOnly? costDate = null;

            if (row.IsBivac)
            {
                value = row.LedgerValue;
                unitCost = row.OnHandBase != 0 ? Math.Round(value / row.OnHandBase, 4) : row.AverageCost;
                source = InventoryValuationCostSources.Fifo;
            }
            else
            {
                unitCost = averages is null ? row.AverageCost ?? 0m : averages.GetValueOrDefault(row.ItemId);
                value = Math.Round(row.OnHandBase * unitCost.Value, 2);
                source = InventoryValuationCostSources.Average;
            }

            if (last)
            {
                // THE LAST COST: Item Definition's (now; purchases keep it), else the latest receipt's on or before the day -
                // a purchase receipt, else an Inventory In. An item with neither keeps its average, and the row says so.
                var stored = asOf is null && row.StoredLastCost is > 0 ? row.StoredLastCost : null;
                var ledger = row.LedgerLastCost is > 0 ? row.LedgerLastCost : null;
                if ((stored ?? ledger) is { } lastCost)
                {
                    unitCost = lastCost;
                    value = Math.Round(row.OnHandBase * lastCost, 2);
                    source = stored is null && row.LedgerLastSource == "InventoryIn"
                        ? InventoryValuationCostSources.LastInventoryIn
                        : InventoryValuationCostSources.LastPurchase;
                    costDate = row.LedgerLastDate is { } date ? DateOnly.FromDateTime(date) : null;
                }
                else if (row.OnHandBase != 0)
                {
                    source = InventoryValuationCostSources.AverageNoLast;
                }
            }

            rows.Add(new InventoryValuationRowDto
            {
                ItemId = row.ItemId,
                ItemCode = row.ItemCode,
                ItemName = row.ItemName,
                ItemFamilyId = row.ItemFamilyId,
                FamilyName = row.FamilyName,
                IsBivac = row.IsBivac,
                WarehouseId = row.WarehouseId,
                WarehouseCode = row.WarehouseCode,
                WarehouseName = row.WarehouseName,
                OnHandBase = row.OnHandBase,
                UnitCost = unitCost,
                CostSource = source,
                CostDate = costDate,
                AverageCost = unitCost,
                InventoryValue = value,
            });
        }

        string? warehouseName = null;
        if (query.WarehouseId is { } id)
        {
            // From the lookup, not from the rows: a parent's rows are the warehouses under it, and an empty warehouse still
            // has a name (a page that says "Stock in —" reads as a bug).
            warehouseName = (await _warehouses.LookupAsync(false, null, id, cancellationToken: cancellationToken)).FirstOrDefault(w => w.Id == id)?.WarehouseName
                            ?? rows.FirstOrDefault(r => r.WarehouseId == id)?.WarehouseName;
        }

        string? familyName = null;
        if (query.FamilyId is { } familyId)
        {
            familyName = rows.FirstOrDefault(r => r.ItemFamilyId == familyId)?.FamilyName
                         ?? (await _families.GetAsync(familyId, cancellationToken))?.FamilyName;
        }

        return Result<InventoryValuationResult>.Success(new InventoryValuationResult
        {
            Items = rows,
            ItemsWithStock = rows.Count(r => r.OnHandBase != 0),
            TotalOnHandBase = rows.Sum(r => r.OnHandBase),
            TotalInventoryValue = rows.Sum(r => r.InventoryValue),
            WarehouseId = query.WarehouseId,
            WarehouseName = warehouseName,
            AsOf = asOf,
            CostBasis = basis,
            FamilyId = query.FamilyId,
            FamilyName = familyName,
            IncludeBivac = query.IncludeBivac,
        });
    }

    /// <summary>
    /// EACH ITEM'S AVERAGE AT THE END OF THE DAY, replayed as inventory.usp_Item_RebuildCosts does it (and the Item Balance
    /// report): a receipt at its cost, an issue and both legs of a transfer at the average then, a cost adjustment spread
    /// over the stock on hand, the average kept while the stock is at or below zero.
    /// </summary>
    private static Dictionary<int, decimal> ReplayAverages(IReadOnlyList<InventoryValuationEventRow> events)
    {
        var averages = new Dictionary<int, decimal>();
        var i = 0;
        while (i < events.Count)
        {
            var itemId = events[i].ItemId;
            decimal onHand = 0, average = 0;
            for (; i < events.Count && events[i].ItemId == itemId; i++)
            {
                var e = events[i];
                if (e.Amount is { } adjustment)
                {
                    if (onHand > 0)
                    {
                        average = Math.Round(average + adjustment / onHand, 6);
                    }
                }
                else if (e.Qty > 0)
                {
                    var cost = e.Cost ?? average;
                    if (onHand + e.Qty > 0)
                    {
                        var before = Math.Max(onHand, 0);
                        average = Math.Round((before * average + e.Qty * cost) / (before + e.Qty), 6);
                    }

                    onHand += e.Qty;
                }
                else
                {
                    onHand += e.Qty;
                }
            }

            averages[itemId] = average;
        }

        return averages;
    }

    public async Task<Result<(byte[] Content, string FileName)>> ExportValuationAsync(
        InventoryValuationQuery query, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        var read = await ValuationAsync(query, permissions, cancellationToken);
        if (read.IsFailure || read.Value is null)
        {
            return Result<(byte[], string)>.Failure(read.ErrorType, read.Error ?? string.Empty, read.Code ?? "ERROR");
        }

        var today = DateOnly.FromDateTime(_clock.GetUtcNow().UtcDateTime);
        var stamp = (read.Value.AsOf ?? today).ToString("yyyyMMdd");
        return Result<(byte[], string)>.Success((BuildValuationWorkbook(read.Value, today), $"StockValuation_{stamp}.xlsx"));
    }

    private static string CostSourceText(InventoryValuationRowDto row) => row.CostSource switch
    {
        InventoryValuationCostSources.Fifo => "First in first out",
        InventoryValuationCostSources.LastPurchase => row.CostDate is { } d ? $"Last purchase ({d:dd/MM/yyyy})" : "Last cost",
        InventoryValuationCostSources.LastInventoryIn => row.CostDate is { } d ? $"Last Inventory In ({d:dd/MM/yyyy})" : "Last Inventory In",
        InventoryValuationCostSources.AverageNoLast => "No last cost: average",
        _ => "Average",
    };

    private static byte[] BuildValuationWorkbook(InventoryValuationResult result, DateOnly today)
    {
        using var workbook = new XLWorkbook();
        var sheet = workbook.AddWorksheet("Stock Valuation");
        var last = result.CostBasis == InventoryValuationCostBases.Last;

        sheet.Cell(1, 1).Value = result.WarehouseName is null ? "Stock Valuation - all warehouses" : $"Stock Valuation - {result.WarehouseName}";
        sheet.Cell(1, 1).Style.Font.Bold = true;
        sheet.Cell(1, 1).Style.Font.FontSize = 14;

        // THE CRITERIA, so a printed sheet says what it is: the day, the cost, the family, the BIVAC items.
        string[] criteria =
        [
            $"Up to date: {(result.AsOf ?? today):dd/MM/yyyy}{(result.AsOf is null ? " (now)" : " (end of day)")}",
            $"Cost: {(last ? "Last cost" : "Average cost")}",
            $"Item family: {result.FamilyName ?? "All families"}",
            $"BIVAC items: {(result.IncludeBivac ? "included (first in first out)" : "left out")}",
        ];
        var row = 2;
        foreach (var line in criteria)
        {
            sheet.Cell(row, 1).Value = line;
            sheet.Cell(row, 1).Style.Font.FontColor = XLColor.FromHtml("#555555");
            row++;
        }

        row++;
        var costHeading = last ? "Last Cost" : "Average Cost";
        string[] columns = result.WarehouseId is null
            ? ["Item Code", "Item Name", "Item Family", "On Hand", costHeading, "Inventory Value", "Cost From"]
            : ["Item Code", "Item Name", "Item Family", "Warehouse", "On Hand", costHeading, "Inventory Value", "Cost From"];
        WriteHeader(sheet, row, columns);

        var firstRow = row + 1;
        foreach (var item in result.Items)
        {
            row++;
            var column = 1;
            sheet.Cell(row, column++).Value = item.ItemCode;
            sheet.Cell(row, column++).Value = item.ItemName;
            sheet.Cell(row, column++).Value = item.FamilyName ?? string.Empty;
            if (result.WarehouseId is not null)
            {
                sheet.Cell(row, column++).Value = item.WarehouseName ?? string.Empty;
            }

            sheet.Cell(row, column++).Value = item.OnHandBase;
            sheet.Cell(row, column++).Value = item.UnitCost is { } cost ? cost : Blank.Value;
            sheet.Cell(row, column++).Value = item.InventoryValue;
            sheet.Cell(row, column).Value = CostSourceText(item);
        }

        var quantityColumn = result.WarehouseId is null ? 4 : 5;
        if (result.Items.Count > 0)
        {
            sheet.Range(firstRow, quantityColumn, row, quantityColumn).Style.NumberFormat.Format = "#,##0";
            sheet.Range(firstRow, quantityColumn + 1, row, quantityColumn + 2).Style.NumberFormat.Format = "#,##0.00";
        }

        row += 2;
        sheet.Cell(row, quantityColumn - 1).Value = "Total";
        sheet.Cell(row, quantityColumn - 1).Style.Font.Bold = true;
        sheet.Cell(row, quantityColumn).Value = result.TotalOnHandBase;
        sheet.Cell(row, quantityColumn).Style.NumberFormat.Format = "#,##0";
        sheet.Cell(row, quantityColumn + 2).Value = result.TotalInventoryValue;
        sheet.Cell(row, quantityColumn + 2).Style.NumberFormat.Format = "#,##0.00";
        sheet.Cell(row, quantityColumn + 2).Style.Font.Bold = true;

        sheet.Columns().AdjustToContents();
        sheet.Column(1).Width = 22;
        sheet.Column(2).Width = 40;

        using var stream = new MemoryStream();
        workbook.SaveAs(stream);
        return stream.ToArray();
    }

    /* ── sales profit ─────────────────────────────────────────────────────────────────────────── */

    public async Task<Result<IReadOnlyList<SalesProfitRowDto>>> SalesProfitAsync(
        SalesProfitQuery query, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        if (!permissions.Contains(Permissions.Sales.ProfitView))
        {
            return Forbidden<IReadOnlyList<SalesProfitRowDto>>(Permissions.Sales.ProfitView);
        }

        if (SalesProfitGroupings.Normalize(query.GroupBy) is null)
        {
            return Result<IReadOnlyList<SalesProfitRowDto>>.Failure(
                ErrorType.Validation,
                "groupBy must be Invoice, Item, Family, Brand, Client, Salesman, Branch, Month or All.", "VALIDATION");
        }

        if (query.DateFrom is { } from && query.DateTo is { } to && from > to)
        {
            return Result<IReadOnlyList<SalesProfitRowDto>>.Failure(
                ErrorType.Validation, "The start date is after the end date.", "VALIDATION");
        }

        return Result<IReadOnlyList<SalesProfitRowDto>>.Success(await _reports.SalesProfitAsync(query, cancellationToken));
    }

    public async Task<Result<(byte[] Content, string FileName)>> ExportSalesProfitAsync(
        SalesProfitQuery query, IReadOnlySet<string> permissions, CancellationToken cancellationToken = default)
    {
        var read = await SalesProfitAsync(query, permissions, cancellationToken);
        if (read.IsFailure || read.Value is null)
        {
            return Result<(byte[], string)>.Failure(read.ErrorType, read.Error ?? string.Empty, read.Code ?? "ERROR");
        }

        var stamp = _clock.GetUtcNow().ToString("yyyyMMdd");
        var grouping = SalesProfitGroupings.Normalize(query.GroupBy) ?? SalesProfitGroupings.Invoice;
        return Result<(byte[], string)>.Success((BuildProfitWorkbook(read.Value, query, grouping), $"SalesProfit_{grouping}_{stamp}.xlsx"));
    }

    /// <summary>
    /// The report as it is read on screen, with the period in the header block: a profit figure
    /// without the dates it covers is not a figure anybody can file.
    /// </summary>
    private static byte[] BuildProfitWorkbook(
        IReadOnlyList<SalesProfitRowDto> rows, SalesProfitQuery query, string grouping)
    {
        using var workbook = new XLWorkbook();
        var sheet = workbook.AddWorksheet("Sales Profit");

        sheet.Cell(1, 1).Value = $"Sales Profit by {grouping}";
        sheet.Cell(1, 1).Style.Font.Bold = true;
        sheet.Cell(1, 1).Style.Font.FontSize = 14;
        sheet.Cell(2, 1).Value =
            $"Period: {(query.DateFrom is { } f ? f.ToString("dd/MM/yyyy") : "from the beginning")} to {(query.DateTo is { } t ? t.ToString("dd/MM/yyyy") : "today")}. Amounts in the base currency.";

        var row = 4;
        string[] columns =
            [grouping, "Invoices", "Returns", "Qty", "Gross Sales", "Discount", "Net Sales", "COGS", "Gross Profit", "GP %", "COGS adjustments"];
        WriteHeader(sheet, row, columns);

        var firstRow = row + 1;
        foreach (var item in rows)
        {
            row++;
            sheet.Cell(row, 1).Value = item.GroupLabel;
            sheet.Cell(row, 2).Value = item.InvoiceCount;
            sheet.Cell(row, 3).Value = item.ReturnCount;
            sheet.Cell(row, 4).Value = item.QuantityBase;
            sheet.Cell(row, 5).Value = item.GrossSalesBase;
            sheet.Cell(row, 6).Value = item.DiscountBase;
            sheet.Cell(row, 7).Value = item.NetSalesBase;
            sheet.Cell(row, 8).Value = item.CogsBase;
            sheet.Cell(row, 9).Value = item.GrossProfitBase;
            sheet.Cell(row, 10).Value = item.GrossProfitPct is { } pct ? pct : Blank.Value;
            sheet.Cell(row, 11).Value = item.CogsAdjustmentsBase;
        }

        if (rows.Count > 0)
        {
            sheet.Range(firstRow, 2, row, 4).Style.NumberFormat.Format = "#,##0";
            sheet.Range(firstRow, 5, row, 9).Style.NumberFormat.Format = "#,##0.00";
            sheet.Range(firstRow, 10, row, 10).Style.NumberFormat.Format = "0.00";
            sheet.Range(firstRow, 11, row, 11).Style.NumberFormat.Format = "#,##0.00";
        }

        row += 2;
        sheet.Cell(row, 1).Value = "Total";
        sheet.Cell(row, 1).Style.Font.Bold = true;
        sheet.Cell(row, 7).Value = rows.Sum(r => r.NetSalesBase);
        sheet.Cell(row, 8).Value = rows.Sum(r => r.CogsBase);
        sheet.Cell(row, 9).Value = rows.Sum(r => r.GrossProfitBase);
        sheet.Cell(row, 11).Value = rows.Sum(r => r.CogsAdjustmentsBase);
        sheet.Range(row, 7, row, 11).Style.NumberFormat.Format = "#,##0.00";
        sheet.Range(row, 7, row, 11).Style.Font.Bold = true;

        sheet.Columns().AdjustToContents();
        sheet.Column(1).Width = 40;

        using var stream = new MemoryStream();
        workbook.SaveAs(stream);
        return stream.ToArray();
    }

    private static void WriteHeader(IXLWorksheet sheet, int row, string[] columns)
    {
        for (var i = 0; i < columns.Length; i++)
        {
            sheet.Cell(row, i + 1).Value = columns[i];
        }

        var range = sheet.Range(row, 1, row, columns.Length);
        range.Style.Font.Bold = true;
        range.Style.Fill.BackgroundColor = XLColor.FromArgb(0xE8, 0xEE, 0xF7);
        range.Style.Border.BottomBorder = XLBorderStyleValues.Thin;
    }
}
