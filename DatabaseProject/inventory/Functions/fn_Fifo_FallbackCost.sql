/* ================================================================== 3. First in first out: the cost of the next pieces */

-- The cost of a piece nobody has: the newest one known in the warehouse, else of the item anywhere, else its average.
CREATE   FUNCTION inventory.fn_Fifo_FallbackCost (@ItemId INT, @WarehouseId INT)
RETURNS DECIMAL(18,6)
AS
BEGIN
    RETURN COALESCE((SELECT TOP (1) UnitCostBase FROM inventory.FifoLayers WHERE ItemId = @ItemId AND WarehouseId = @WarehouseId ORDER BY LayerDate DESC, Id DESC),
                    (SELECT TOP (1) UnitCostBase FROM inventory.FifoLayers WHERE ItemId = @ItemId ORDER BY LayerDate DESC, Id DESC),
                    (SELECT AverageCost FROM inventory.Items WHERE Id = @ItemId), 0);
END

GO

