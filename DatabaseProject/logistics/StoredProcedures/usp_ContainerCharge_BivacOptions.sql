--   1) the active BIVAC items with what the company holds of each;
--   2) with @ItemId: one row per container - the warehouse its piece is taken from (its own, or the one sent), and what
--      that piece costs first in first out. Containers that share a warehouse take one piece after the other, in the
--      order their charges are posted (the container's id): the first the oldest piece, the second the next...
--      HasPiece = 0: no piece is left for it there (CostBase is then the newest known cost, a proposal only).
CREATE   PROCEDURE logistics.usp_ContainerCharge_BivacOptions
    @Containers logistics.tvp_ContainerBivac READONLY,
    @ItemId     INT = NULL
AS
BEGIN
    SET NOCOUNT ON;

    SELECT i.Id AS ItemId, i.ItemCode, i.ItemName,
           OnHandBase = ISNULL((SELECT SUM(l.QtyRemaining) FROM inventory.FifoLayers l
                                INNER JOIN masterdata.Warehouses w ON w.Id = l.WarehouseId AND w.IsTransit = 0
                                WHERE l.ItemId = i.Id), 0)
    FROM inventory.Items i
    WHERE i.IsBivac = 1 AND i.IsActive = 1
    ORDER BY i.ItemCode;

    SELECT r.ContainerId, r.ContainerRef, ItemId = @ItemId, r.WarehouseId, r.WarehouseCode, r.WarehouseName,
           AvailableBase = ISNULL(f.AvailableBase, 0),
           HasPiece = CAST(CASE WHEN f.CoveredBase >= 1 THEN 1 ELSE 0 END AS BIT),
           CostBase = CAST(ROUND(f.UnitCostBase, 2) AS DECIMAL(18,2)),
           OldestDate = CAST(f.OldestDate AS DATE)
    FROM (SELECT bw.ContainerId, bw.ContainerRef, bw.WarehouseId, bw.WarehouseCode, bw.WarehouseName,
                 Skipped = ROW_NUMBER() OVER (PARTITION BY bw.WarehouseId ORDER BY bw.ContainerId) - 1
          FROM @Containers x
          CROSS APPLY logistics.fn_Container_BivacWarehouse(x.ContainerId, x.WarehouseId) bw) r
    OUTER APPLY (SELECT c.AvailableBase, c.CoveredBase, c.UnitCostBase, c.OldestDate
                 FROM inventory.fn_Fifo_Cost(@ItemId, r.WarehouseId, r.Skipped, 1) c
                 WHERE r.WarehouseId IS NOT NULL) f
    WHERE @ItemId IS NOT NULL
    ORDER BY r.ContainerRef;
END

GO

