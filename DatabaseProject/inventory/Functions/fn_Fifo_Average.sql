-- an item that never had a layer.
CREATE   FUNCTION inventory.fn_Fifo_Average (@ItemId INT)
RETURNS TABLE
AS
RETURN
    SELECT AverageCost = CAST(COALESCE(SUM(l.QtyRemaining * l.UnitCostBase) / NULLIF(SUM(l.QtyRemaining), 0),
                                       (SELECT TOP (1) n.UnitCostBase FROM inventory.FifoLayers n WHERE n.ItemId = @ItemId ORDER BY n.LayerDate DESC, n.Id DESC)) AS DECIMAL(18,6))
    FROM inventory.FifoLayers l
    WHERE l.ItemId = @ItemId
    HAVING COUNT(*) > 0;

GO

