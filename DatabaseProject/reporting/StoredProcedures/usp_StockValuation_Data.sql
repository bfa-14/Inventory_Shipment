/* ================================================================== 11. Stock Valuation: up to a date, by family, with or without the BIVAC items */

-- WHAT THE STOCK WAS WORTH AT THE END OF A DAY (Reports > Stock Valuation).
--   @AsOf        NULL = now; a date = everything dated up to the end of that day (the ledger's MovementDate, as the Item
--                Balance report).
--   @WarehouseId NULL = the company, one row per item; a warehouse = it and those under it, one row per item and warehouse.
--   @FamilyId    the family and its sub-families.
--   @IncludeBivac 0 (the default) leaves the BIVAC items out.
-- 1) the rows: the pieces, and what the API needs to price them -
--      AverageCost  the item's stored average: right for "now"; for a date the API replays it from 2);
--      LedgerValue  the sum of the rows' quantity x cost: a BIVAC item's value on any date (first in first out wrote the
--                   cost of the pieces taken on each out);
--      StoredLastCost  Item Definition's last cost (now only; purchases keep it);
--      LedgerLastCost  the cost of the latest receipt on or before the date: a purchase receipt (goods receipt, container
--                   offload, local invoice of before goods receipts), else an Inventory In - for a BIVAC item the newest
--                   of both; LedgerLastSource says which ('Purchase', 'InventoryIn'), LedgerLastDate when.
-- 2) for a date only: the events of the listed items that hold stock and are not BIVAC items, in the cost replay's order
--    (usp_Item_RebuildCosts; a document cancelled before the day ended is left out with its reversal), so the API replays
--    each item's average to that day.
CREATE   PROCEDURE reporting.usp_StockValuation_Data
    @WarehouseId  INT  = NULL,
    @FamilyId     INT  = NULL,
    @IncludeBivac BIT  = 0,
    @AsOf         DATE = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @End DATETIME2(3) = CASE WHEN @AsOf IS NOT NULL THEN DATEADD(DAY, 1, CAST(@AsOf AS DATETIME2(3))) END;
    SET @IncludeBivac = ISNULL(@IncludeBivac, 0);

    CREATE TABLE #Wh (WarehouseId INT NOT NULL PRIMARY KEY);
    IF @WarehouseId IS NOT NULL
        INSERT INTO #Wh (WarehouseId) SELECT Id FROM masterdata.fn_Warehouse_Subtree(@WarehouseId);

    CREATE TABLE #Items (ItemId INT NOT NULL PRIMARY KEY);
    WITH fam AS
    (
        SELECT f.Id FROM masterdata.ItemFamilies f WHERE f.Id = @FamilyId
        UNION ALL
        SELECT c.Id FROM masterdata.ItemFamilies c INNER JOIN fam ON c.ParentId = fam.Id
    )
    INSERT INTO #Items (ItemId)
    SELECT i.Id FROM inventory.Items i
    WHERE (@FamilyId IS NULL OR i.ItemFamilyId IN (SELECT Id FROM fam))
      AND (@IncludeBivac = 1 OR i.IsBivac = 0);

    CREATE TABLE #Stock (ItemId INT NOT NULL, WarehouseId INT NOT NULL, OnHand INT NOT NULL, LedgerValue DECIMAL(38,6) NOT NULL,
                         PRIMARY KEY (ItemId, WarehouseId));
    INSERT INTO #Stock (ItemId, WarehouseId, OnHand, LedgerValue)
    SELECT m.ItemId, m.WarehouseId, SUM(m.QuantityBase), SUM(CAST(m.QuantityBase AS DECIMAL(38,6)) * ISNULL(m.UnitCostBase, 0))
    FROM inventory.StockMovements m
    INNER JOIN #Items x ON x.ItemId = m.ItemId
    WHERE (@End IS NULL OR m.MovementDate < @End)
      AND (@WarehouseId IS NULL OR m.WarehouseId IN (SELECT WarehouseId FROM #Wh))
    GROUP BY m.ItemId, m.WarehouseId;

    -- the rows: the company view lists every active item (as it always did) and any other that holds stock; a warehouse
    -- view the items that moved there
    CREATE TABLE #Rows (ItemId INT NOT NULL, WarehouseId INT NULL, OnHand INT NOT NULL, LedgerValue DECIMAL(38,6) NOT NULL);
    IF @WarehouseId IS NULL
        INSERT INTO #Rows (ItemId, WarehouseId, OnHand, LedgerValue)
        SELECT x.ItemId, NULL, ISNULL(s.OnHand, 0), ISNULL(s.LedgerValue, 0)
        FROM #Items x
        INNER JOIN inventory.Items i ON i.Id = x.ItemId
        LEFT JOIN (SELECT ItemId, OnHand = SUM(OnHand), LedgerValue = SUM(LedgerValue) FROM #Stock GROUP BY ItemId) s ON s.ItemId = x.ItemId
        WHERE i.IsActive = 1 OR ISNULL(s.OnHand, 0) <> 0;
    ELSE
        INSERT INTO #Rows (ItemId, WarehouseId, OnHand, LedgerValue)
        SELECT s.ItemId, s.WarehouseId, s.OnHand, s.LedgerValue
        FROM #Stock s
        INNER JOIN inventory.Items i ON i.Id = s.ItemId
        WHERE i.IsActive = 1 OR s.OnHand <> 0;

    /* -- 1) the rows ------------------------------------------------------------------------------------------------ */
    SELECT r.ItemId, i.ItemCode, i.ItemName, i.ItemFamilyId, f.FamilyName, i.IsBivac, i.IsActive,
           r.WarehouseId, w.WarehouseCode, w.WarehouseName,
           OnHandBase = r.OnHand,
           i.AverageCost,
           LedgerValue = CAST(r.LedgerValue AS DECIMAL(18,2)),
           StoredLastCost = CASE WHEN @End IS NULL THEN i.LastCost END,
           LedgerLastCost = lc.UnitCostBase, LedgerLastSource = lc.Source, LedgerLastDate = CAST(lc.MovementDate AS DATE)
    FROM #Rows r
    INNER JOIN inventory.Items i           ON i.Id = r.ItemId
    LEFT  JOIN masterdata.ItemFamilies f   ON f.Id = i.ItemFamilyId
    LEFT  JOIN masterdata.Warehouses w     ON w.Id = r.WarehouseId
    OUTER APPLY (SELECT TOP (1) m.UnitCostBase, m.MovementDate,
                        Source = CASE WHEN m.DocumentFamily = N'Purchase' THEN N'Purchase' ELSE N'InventoryIn' END
                 FROM inventory.StockMovements m
                 WHERE m.ItemId = r.ItemId AND r.OnHand <> 0
                   AND m.QuantityBase > 0 AND m.IsReversal = 0 AND m.UnitCostBase IS NOT NULL
                   AND (@End IS NULL OR m.MovementDate < @End)
                   AND ((m.DocumentFamily = N'Purchase' AND m.DocumentTypeCode IN (N'GRN', N'CNT', N'PINV')) OR m.DocumentFamily = N'Inventory')
                   AND NOT EXISTS (SELECT 1 FROM inventory.StockMovements x
                                   WHERE x.DocumentFamily = m.DocumentFamily AND x.DocumentTypeCode = m.DocumentTypeCode AND x.DocumentId = m.DocumentId
                                     AND x.IsReversal = 1 AND (@End IS NULL OR x.MovementDate < @End)
                                     AND (m.DocumentTypeCode <> N'CNT' OR x.DocumentNumber = m.DocumentNumber))
                 ORDER BY CASE WHEN i.IsBivac = 0 AND m.DocumentFamily = N'Purchase' THEN 0 ELSE 1 END, m.MovementDate DESC, m.Id DESC) lc
    ORDER BY i.ItemCode, w.WarehouseCode;

    /* -- 2) for a date: the events to replay the average from ------------------------------------------------------- */
    IF @End IS NOT NULL
    BEGIN
        CREATE TABLE #Replay (ItemId INT NOT NULL PRIMARY KEY);
        INSERT INTO #Replay (ItemId)
        SELECT DISTINCT r.ItemId FROM #Rows r INNER JOIN inventory.Items i ON i.Id = r.ItemId
        WHERE r.OnHand <> 0 AND i.IsBivac = 0;

        CREATE TABLE #Undone (DocumentFamily NVARCHAR(20) COLLATE DATABASE_DEFAULT NOT NULL, DocumentTypeCode NVARCHAR(20) COLLATE DATABASE_DEFAULT NOT NULL,
                              DocumentId INT NOT NULL, DocumentNumber NVARCHAR(30) COLLATE DATABASE_DEFAULT NOT NULL);
        INSERT INTO #Undone (DocumentFamily, DocumentTypeCode, DocumentId, DocumentNumber)
        SELECT DISTINCT m.DocumentFamily, m.DocumentTypeCode, m.DocumentId, m.DocumentNumber
        FROM inventory.StockMovements m
        INNER JOIN #Replay p ON p.ItemId = m.ItemId
        WHERE m.IsReversal = 1 AND m.MovementDate < @End;
        CREATE INDEX IX_Undone ON #Undone (DocumentFamily, DocumentTypeCode, DocumentId);

        SELECT e.ItemId, e.Qty, e.Cost, e.Amount
        FROM
        (
            SELECT m.ItemId, EventAt = m.MovementDate, Src = 1, SrcId = m.Id, Qty = m.QuantityBase,
                   Cost = CASE WHEN m.DocumentFamily = N'Transfer' AND m.QuantityBase > 0 THEN NULL ELSE m.UnitCostBase END,
                   Amount = CAST(NULL AS DECIMAL(18,2))
            FROM inventory.StockMovements m
            INNER JOIN #Replay p ON p.ItemId = m.ItemId
            WHERE m.MovementDate < @End
              AND NOT EXISTS (SELECT 1 FROM #Undone u WHERE u.DocumentFamily = m.DocumentFamily AND u.DocumentTypeCode = m.DocumentTypeCode
                                                        AND u.DocumentId = m.DocumentId
                                                        AND (m.DocumentTypeCode <> N'CNT' OR u.DocumentNumber = m.DocumentNumber))
            UNION ALL
            SELECT a.ItemId, a.AdjustmentDate, 2, a.Id, 0, NULL, a.AmountBase
            FROM inventory.CostAdjustments a
            INNER JOIN #Replay p ON p.ItemId = a.ItemId
            WHERE a.Kind = N'Inventory' AND a.AdjustmentDate < @End
        ) e
        ORDER BY e.ItemId, e.EventAt, e.Src, e.SrcId;
    END
END

GO

