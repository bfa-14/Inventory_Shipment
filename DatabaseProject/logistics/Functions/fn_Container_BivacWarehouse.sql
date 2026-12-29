-- own; NULL when that one is not an active warehouse at the bottom of the tree (an On the way warehouse is not one).
CREATE   FUNCTION logistics.fn_Container_BivacWarehouse (@ContainerId INT, @WarehouseId INT)
RETURNS TABLE
AS
RETURN
SELECT c.Id AS ContainerId, c.ContainerRef, WarehouseId = w.Id, w.WarehouseCode, w.WarehouseName
FROM logistics.Containers c
LEFT JOIN masterdata.Warehouses w ON w.Id = ISNULL(@WarehouseId, c.WarehouseId) AND w.IsActive = 1 AND masterdata.fn_Warehouse_IsLeaf(w.Id) = 1
WHERE c.Id = @ContainerId;

GO

