namespace Inventory_Shipment.Model.DTOs.Inventory;

/// <summary>What Reports › Stock Valuation is asked (script 124). Everything is optional: with nothing it is today's stock at the average cost, BIVAC items left out.</summary>
public sealed class InventoryValuationQuery
{
    /// <summary>A warehouse and those under it, one row per item and warehouse. Null: the company, one row per item.</summary>
    public int? WarehouseId { get; init; }

    /// <summary>An item family and its sub-families.</summary>
    public int? FamilyId { get; init; }

    /// <summary>BIVAC items are left out unless this is on.</summary>
    public bool IncludeBivac { get; init; }

    /// <summary>The stock at the end of that day. Null, today or later: the stock now.</summary>
    public DateOnly? AsOf { get; init; }

    /// <summary><see cref="InventoryValuationCostBases.Average"/> (the default) or <see cref="InventoryValuationCostBases.Last"/>.</summary>
    public string? CostBasis { get; init; }
}

public static class InventoryValuationCostBases
{
    public const string Average = "average";
    public const string Last = "last";

    /// <summary>The basis as the service names it, or null when it is neither.</summary>
    public static string? Normalize(string? value) => value?.Trim().ToLowerInvariant() switch
    {
        null or "" or Average => Average,
        Last => Last,
        _ => null,
    };
}

/// <summary>Where a row's unit cost comes from: the page says it beside the figure.</summary>
public static class InventoryValuationCostSources
{
    /// <summary>The item's moving average (the company's), now or replayed to the date.</summary>
    public const string Average = "Average";

    /// <summary>A BIVAC item: what its pieces left cost, first in first out.</summary>
    public const string Fifo = "Fifo";

    /// <summary>The cost of its latest purchase receipt.</summary>
    public const string LastPurchase = "LastPurchase";

    /// <summary>The cost of its latest Inventory In (an item no purchase brought in).</summary>
    public const string LastInventoryIn = "LastInventoryIn";

    /// <summary>Last cost was asked and the item has none: its average.</summary>
    public const string AverageNoLast = "AverageNoLast";
}

/// <summary>
/// One item's stock and what it is worth: on hand × its unit cost.
///
/// THE AVERAGE IS THE ITEM'S, not the warehouse's. A moving average is kept per item, so the value
/// of one warehouse's stock is that warehouse's quantity at the company-wide average — which is
/// what the ledger charges a sale out of any warehouse at. A BIVAC ITEM is the exception (script 124): its pieces leave
/// first in first out, so its value is what the pieces left cost, warehouse by warehouse.
/// </summary>
public sealed class InventoryValuationRowDto
{
    public int ItemId { get; init; }
    public string ItemCode { get; init; } = string.Empty;
    public string ItemName { get; init; } = string.Empty;
    public int? ItemFamilyId { get; init; }
    public string? FamilyName { get; init; }
    public bool IsBivac { get; init; }

    /// <summary>Null on the company-wide view (every warehouse together).</summary>
    public int? WarehouseId { get; init; }

    public string? WarehouseCode { get; init; }
    public string? WarehouseName { get; init; }
    public decimal OnHandBase { get; init; }

    /// <summary>The cost the value is worked out at: the average or the last cost, as asked.</summary>
    public decimal? UnitCost { get; init; }

    /// <summary>One of <see cref="InventoryValuationCostSources"/>.</summary>
    public string CostSource { get; init; } = InventoryValuationCostSources.Average;

    /// <summary>The date of the receipt a last cost comes from.</summary>
    public DateOnly? CostDate { get; init; }

    /// <summary>The same figure as <see cref="UnitCost"/>: kept for the clients that read it under this name.</summary>
    public decimal? AverageCost { get; init; }

    public decimal InventoryValue { get; init; }
}

/// <summary>The valuation rows and what they add up to, so the page does not have to sum a page of them.</summary>
public sealed class InventoryValuationResult
{
    public IReadOnlyList<InventoryValuationRowDto> Items { get; init; } = [];

    /// <summary>Items with stock on hand (a zero-stock item is listed but does not count as a line of inventory).</summary>
    public int ItemsWithStock { get; init; }

    public decimal TotalOnHandBase { get; init; }
    public decimal TotalInventoryValue { get; init; }

    /// <summary>Null on the company-wide view.</summary>
    public int? WarehouseId { get; init; }

    public string? WarehouseName { get; init; }

    /// <summary>The day the stock is valued at the end of. Null: now.</summary>
    public DateOnly? AsOf { get; init; }

    public string CostBasis { get; init; } = InventoryValuationCostBases.Average;
    public int? FamilyId { get; init; }
    public string? FamilyName { get; init; }
    public bool IncludeBivac { get; init; }
}

/// <summary>A row of reporting.usp_StockValuation_Data, before the service prices it.</summary>
public sealed class InventoryValuationDataRow
{
    public int ItemId { get; init; }
    public string ItemCode { get; init; } = string.Empty;
    public string ItemName { get; init; } = string.Empty;
    public int? ItemFamilyId { get; init; }
    public string? FamilyName { get; init; }
    public bool IsBivac { get; init; }
    public int? WarehouseId { get; init; }
    public string? WarehouseCode { get; init; }
    public string? WarehouseName { get; init; }
    public int OnHandBase { get; init; }
    public decimal? AverageCost { get; init; }
    public decimal LedgerValue { get; init; }
    public decimal? StoredLastCost { get; init; }
    public decimal? LedgerLastCost { get; init; }
    public string? LedgerLastSource { get; init; }
    public DateTime? LedgerLastDate { get; init; }
}

/// <summary>An event of the average's replay (a date was asked): a movement (Amount null) or a cost adjustment (Qty 0).</summary>
public sealed class InventoryValuationEventRow
{
    public int ItemId { get; init; }
    public int Qty { get; init; }
    public decimal? Cost { get; init; }
    public decimal? Amount { get; init; }
}
