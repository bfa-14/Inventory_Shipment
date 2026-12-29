-- item and warehouse take one after the other. An item that is not a BIVAC item: its average.
CREATE   PROCEDURE inventory.usp_Fifo_Costs
    @Lines inventory.tvp_FifoLine READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SELECT l.LineNumber, l.ItemId, l.WarehouseId, i.IsBivac,
           AvailableBase = CASE WHEN i.IsBivac = 1 THEN f.AvailableBase ELSE inventory.fn_StockOnHand(l.ItemId, l.WarehouseId) END,
           CoveredBase   = CASE WHEN i.IsBivac = 1 THEN f.CoveredBase END,
           UnitCostBase  = CASE WHEN i.IsBivac = 1 THEN f.UnitCostBase ELSE i.AverageCost END,
           OldestDate    = CASE WHEN i.IsBivac = 1 THEN CAST(f.OldestDate AS DATE) END
    FROM (SELECT x.*, Skipped = ISNULL(SUM(x.QuantityBase) OVER (PARTITION BY x.ItemId, x.WarehouseId ORDER BY x.LineNumber
                                                                 ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
          FROM @Lines x) l
    INNER JOIN inventory.Items i ON i.Id = l.ItemId
    OUTER APPLY inventory.fn_Fifo_Cost(l.ItemId, l.WarehouseId, l.Skipped, l.QuantityBase) f
    ORDER BY l.LineNumber;
END

GO

