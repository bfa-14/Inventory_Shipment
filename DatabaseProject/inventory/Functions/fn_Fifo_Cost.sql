-- containers before this one). UnitCostBase = their weighted cost (a piece that is not there at the newest known cost);
-- CoveredBase = how many are there, AvailableBase = all that is left in the warehouse, OldestDate = when the first came in.
CREATE   FUNCTION inventory.fn_Fifo_Cost (@ItemId INT, @WarehouseId INT, @SkipBase INT, @QtyBase INT)
RETURNS TABLE
AS
RETURN
    SELECT AvailableBase = ISNULL(x.AvailableBase, 0),
           CoveredBase   = ISNULL(x.CoveredBase, 0),
           UnitCostBase  = CAST((ISNULL(x.CostBase, 0) + (q.Qty - ISNULL(x.CoveredBase, 0)) * CASE WHEN q.Qty > ISNULL(x.CoveredBase, 0)
                                                                                                   THEN inventory.fn_Fifo_FallbackCost(@ItemId, @WarehouseId) ELSE 0 END)
                                / q.Qty AS DECIMAL(18,6)),
           x.OldestDate
    FROM (SELECT Qty = CASE WHEN @QtyBase > 0 THEN @QtyBase ELSE 1 END, Skipped = CASE WHEN @SkipBase > 0 THEN @SkipBase ELSE 0 END) q
    OUTER APPLY (SELECT AvailableBase = SUM(l.QtyRemaining),
                        CoveredBase   = SUM(t.Take),
                        CostBase      = SUM(t.Take * l.UnitCostBase),
                        OldestDate    = MIN(CASE WHEN t.Take > 0 THEN l.LayerDate END)
                 FROM (SELECT QtyRemaining, UnitCostBase, LayerDate,
                              Upto = SUM(QtyRemaining) OVER (ORDER BY LayerDate, Id ROWS UNBOUNDED PRECEDING)
                       FROM inventory.FifoLayers
                       WHERE ItemId = @ItemId AND WarehouseId = @WarehouseId AND QtyRemaining > 0) l
                 CROSS APPLY (SELECT Lo = CASE WHEN l.Upto - l.QtyRemaining > q.Skipped THEN l.Upto - l.QtyRemaining ELSE q.Skipped END,
                                     Hi = CASE WHEN l.Upto < q.Skipped + q.Qty THEN l.Upto ELSE q.Skipped + q.Qty END) o
                 CROSS APPLY (SELECT Take = CASE WHEN o.Hi > o.Lo THEN o.Hi - o.Lo ELSE 0 END) t) x;

GO

