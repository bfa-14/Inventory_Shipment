-- cost on each line. Nothing else changes.

CREATE   PROCEDURE inventory.usp_StockDocument_Get
    @Id INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT d.Id, d.DocumentTypeId, dt.Code AS DocumentTypeCode, dt.Name AS DocumentTypeName, dt.StockDirection, dt.NumberOnPost,
           d.DocumentNumber, d.DocumentDate, d.BranchId, b.BranchCode, b.BranchName,
           d.WarehouseId, w.WarehouseCode, w.WarehouseName, d.ReasonId, r.ReasonCode, r.ReasonName,
           d.ReferenceNo, d.CurrencyId, c.CurrencyCode, c.DecimalPlaces, d.ExchangeRate, d.Notes, d.Status,
           d.TotalItems, d.TotalQuantity, d.TotalCost,
           CostTypable = CAST(CASE WHEN dt.StockDirection = -1 AND dt.BivacItemsOnly = 1 THEN 1 ELSE 0 END AS BIT),   -- (124)
           d.PostedAtUtc, d.PostedBy, pu.FullName AS PostedByName,
           d.CancelledAtUtc, d.CancelledBy, xu.FullName AS CancelledByName, d.CancelReason,
           d.CreatedAtUtc, d.CreatedBy, cu.FullName AS CreatedByName, d.UpdatedAtUtc, d.UpdatedBy, uu.FullName AS UpdatedByName,
           d.RowVersion
    FROM inventory.StockDocuments d
    INNER JOIN inventory.DocumentTypes dt ON dt.Id = d.DocumentTypeId
    INNER JOIN masterdata.Branches b      ON b.Id = d.BranchId
    INNER JOIN masterdata.Warehouses w    ON w.Id = d.WarehouseId
    INNER JOIN masterdata.Currencies c    ON c.Id = d.CurrencyId
    LEFT  JOIN inventory.StockReasons r   ON r.Id = d.ReasonId
    LEFT  JOIN security.Users cu ON cu.Id = d.CreatedBy
    LEFT  JOIN security.Users uu ON uu.Id = d.UpdatedBy
    LEFT  JOIN security.Users pu ON pu.Id = d.PostedBy
    LEFT  JOIN security.Users xu ON xu.Id = d.CancelledBy
    WHERE d.Id = @Id;

    SELECT l.Id, l.DocumentId, l.LineNumber, l.ItemId, i.ItemCode, i.ItemName,
           l.ItemUnitId, ut.UnitTypeName, iu.SkuCode, iu.Barcode, l.PackingFormula,
           l.WarehouseId, w.WarehouseCode, w.WarehouseName, l.ExpiryDate, l.Quantity, l.QuantityBase,
           l.UnitCost, l.LineTotal, l.Notes, l.SourceLineId,
           OnHandBase = inventory.fn_StockOnHand(l.ItemId, l.WarehouseId),
           -- (124) first in first out: a BIVAC item, whether the line's cost was typed, and what its pieces cost per unit
           --       of the line - as posted, or on a draft what the oldest pieces of its warehouse cost now
           i.IsBivac, l.CostTyped,
           FifoUnitCost = CAST(CASE WHEN l.IsDraftOut = 1 AND i.IsBivac = 1 THEN ROUND(f.UnitCostBase * l.PackingFormula, 4) ELSE l.FifoUnitCost END AS DECIMAL(18,4)),
           FifoAvailableBase = CASE WHEN l.IsDraftOut = 1 AND i.IsBivac = 1 THEN f.AvailableBase END,
           FifoOldestDate = CASE WHEN l.IsDraftOut = 1 AND i.IsBivac = 1 THEN CAST(f.OldestDate AS DATE) END
    FROM (SELECT x.*, IsDraftOut = CASE WHEN d.Status = 1 AND dt.StockDirection = -1 THEN 1 ELSE 0 END,
                 Skipped = ISNULL(SUM(x.QuantityBase) OVER (PARTITION BY x.ItemId, x.WarehouseId ORDER BY x.LineNumber
                                                            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
          FROM inventory.StockDocumentLines x
          INNER JOIN inventory.StockDocuments d ON d.Id = x.DocumentId
          INNER JOIN inventory.DocumentTypes dt ON dt.Id = d.DocumentTypeId
          WHERE x.DocumentId = @Id) l
    INNER JOIN inventory.Items i        ON i.Id = l.ItemId
    INNER JOIN inventory.ItemUnits iu   ON iu.Id = l.ItemUnitId
    INNER JOIN masterdata.UnitTypes ut  ON ut.Id = iu.UnitTypeId
    INNER JOIN masterdata.Warehouses w  ON w.Id = l.WarehouseId
    OUTER APPLY (SELECT c.UnitCostBase, c.AvailableBase, c.OldestDate
                 FROM inventory.fn_Fifo_Cost(l.ItemId, l.WarehouseId, l.Skipped, l.QuantityBase) c
                 WHERE l.IsDraftOut = 1 AND i.IsBivac = 1) f
    ORDER BY l.LineNumber;

    SELECT f.Id, f.DocumentId, f.FileName, f.ContentType, f.SizeBytes, f.CreatedAtUtc, u.FullName AS CreatedByName
    FROM inventory.StockDocumentFiles f
    LEFT JOIN security.Users u ON u.Id = f.CreatedBy
    WHERE f.DocumentId = @Id
    ORDER BY f.CreatedAtUtc DESC;

    SELECT a.Id, a.Action, a.Details, a.UserId, u.FullName AS UserName, a.AtUtc
    FROM inventory.StockDocumentAudit a
    LEFT JOIN security.Users u ON u.Id = a.UserId
    WHERE a.DocumentId = @Id
    ORDER BY a.AtUtc DESC, a.Id DESC;
END

GO

