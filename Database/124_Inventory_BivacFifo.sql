SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

/* =====================================================================================
   Inventory_Shipment - 124: INVENTORY - BIVAC ITEMS LEAVE FIRST IN FIRST OUT, STOCK VALUATION TO A DATE (prompt 54)

   The owner: "In bivac out enable to enter the cost and warehouse, and works as first in first out according to
   inventory in. Remove the idea of bivac cost per port. Payment in charges if the item is bivac cost, can be editable
   and first in first out. Bivac charge type check that it is not hardcoded as type. Stock valuation till specified date,
   item family, flag to include bivac which is by default excluded. ... switch between average cost and last cost."

   1. A BIVAC ITEM (inventory.Items.IsBivac) LEAVES STOCK FIRST IN FIRST OUT, per warehouse; every other item keeps the
      company's weighted average. Each piece that comes in is a layer (inventory.FifoLayers: the pieces, their cost, the
      date they came in); each piece that leaves takes the oldest pieces of its warehouse (inventory.FifoConsumptions).
      Kept by ONE trigger under every document that writes the ledger (inventory.TR_StockMovements_Fifo), as the warehouse
      access of script 92: no posting procedure of another family is re-created. The ledger row of an out carries the
      cost of the pieces it took, so the value of a BIVAC item on any date is the sum of its ledger rows.
        - a cancelled out gives its pieces back to the layers they came from;
        - a cancelled in takes its pieces away, only while none of them left: 62018;
        - a transfer moves the pieces with their cost and their date;
        - the trigger never refuses because pieces are missing (each document's own stock check decides): what is not
          there leaves at the newest known cost, and takes the pieces of the next one that comes in.
      The item's average cost is then the average of the pieces left (inventory.fn_Fifo_Average).
   2. A BIVAC OUT PROPOSES THAT COST AND ITS COST MAY BE TYPED: StockDocumentLines.CostTyped, FifoUnitCost. A typed cost is
      the document's (and the container's); the stock keeps the real cost of its pieces, and the difference is shown.
   3. THE BIVAC COST PER PORT IS GONE (script 97): inventory.ItemBivacPortCosts and its procedures stay, unread. A BIVAC
      charge proposes the cost of the oldest piece of its warehouse - the container's, or the one chosen on the charge -
      each container of one call the next piece; the amount may be typed. Posting takes the piece first, and an amount
      nobody typed becomes what the piece really cost. ContainerCharges.BivacWarehouseId, BivacCostTyped, BivacFifoCostBase.
   4. "BIVAC CHARGE" IS A TICK ON THE CHARGE TYPE (purchase.ChargeTypes.IsBivac), no longer the code BIV; the types used so
      far are ticked once (inventory.OneTimeSteps, 124.BivacChargeType).
   5. STOCK VALUATION: reporting.usp_StockValuation_Data - up to a date, by warehouse and item family (its sub-families
      with it), BIVAC items left out unless asked for, at the average cost or the last cost. The Dashboard's stock value,
      its stock by warehouse and its slow-moving stock leave the BIVAC items out as well.

   Re-created from their current bodies: inventory.usp_StockDocument_Save (94), _Post (72), _Get (15), usp_Item_RebuildCosts
   (90), usp_Item_Update (90); purchase.usp_ChargeType_Save, _Search, _Lookup (102); logistics.fn_ContainerCharge_BivacBlock,
   usp_ContainerCharge_BivacOptions, _PostBivacOut (97), _Create, _Update, _CopyToContainers, _Post, _Get (113),
   _PostPreview (118); reporting.usp_Dashboard_Summary, _Charts, _Insights (117), usp_ItemBalance_Data (114).
   At the first run every BIVAC item's pieces are worked out from its stock history (inventory.usp_Fifo_Rebuild), the
   cancelled documents left out: the ledger rows that took BIVAC pieces out get the cost of those pieces (the documents
   keep theirs). The BIVAC drafts already entered keep their amounts (124.BivacDraftsTyped).
   New error: 62018. No permission. Requires scripts 97, 102, 113, 114, 117 and 118. Idempotent.
   ===================================================================================== */

USE [Inventory_Shipment];
GO

IF COL_LENGTH(N'logistics.ContainerCharges', N'BivacItemId') IS NULL                   -- 97
   OR COL_LENGTH(N'purchase.ChargeTypes', N'IsDeduction') IS NULL                      -- 102
   OR COL_LENGTH(N'logistics.ContainerCharges', N'PaymentType') IS NULL                -- 113
   OR OBJECT_ID(N'reporting.usp_ItemBalance_Data', N'P') IS NULL                       -- 103, 114
   OR OBJECT_ID(N'reporting.usp_Dashboard_Insights', N'P') IS NULL                     -- 116, 117
   OR OBJECT_ID(N'logistics.usp_ContainerCharge_PostPreview', N'P') IS NULL            -- 118
   OR OBJECT_ID(N'inventory.OneTimeSteps', N'U') IS NULL                               -- 89
    THROW 50000, 'Script 124 requires scripts 97, 102, 113, 114, 117 and 118: apply them first.', 1;
GO

/* ================================================================== 1. Columns, tables, types */

IF COL_LENGTH(N'inventory.StockDocumentLines', N'CostTyped') IS NULL
BEGIN
    ALTER TABLE inventory.StockDocumentLines ADD
        CostTyped    BIT NOT NULL CONSTRAINT DF_StockDocumentLines_CostTyped DEFAULT (0),   -- (124) the unit cost was typed (BIVAC Out)
        FifoUnitCost DECIMAL(18,4) NULL;                                                     -- (124) first in first out, per unit of the line (BIVAC items)
    PRINT 'StockDocumentLines: added CostTyped, FifoUnitCost';
END
GO

IF COL_LENGTH(N'purchase.ChargeTypes', N'IsBivac') IS NULL
BEGIN
    ALTER TABLE purchase.ChargeTypes ADD
        IsBivac BIT NOT NULL CONSTRAINT DF_ChargeTypes_IsBivac DEFAULT (0),
        CONSTRAINT CK_ChargeTypes_BivacNotDeduction CHECK (IsBivac = 0 OR IsDeduction = 0);
    PRINT 'ChargeTypes: added IsBivac';
END
GO

IF COL_LENGTH(N'logistics.ContainerCharges', N'BivacWarehouseId') IS NULL
BEGIN
    ALTER TABLE logistics.ContainerCharges ADD
        BivacWarehouseId  INT NULL CONSTRAINT FK_ContainerCharges_BivacWarehouse REFERENCES masterdata.Warehouses (Id),   -- (124) where its piece is taken from
        BivacCostTyped    BIT NOT NULL CONSTRAINT DF_ContainerCharges_BivacTyped DEFAULT (0),                             -- (124) the amount was typed
        BivacFifoCostBase DECIMAL(18,4) NULL;                                                                             -- (124) what the piece really cost (posted)
    PRINT 'ContainerCharges: added BivacWarehouseId, BivacCostTyped, BivacFifoCostBase';
END
GO

-- THE PIECES OF A BIVAC ITEM, one layer per receipt and warehouse. MovementId is the ledger row that brought them; no
-- foreign key to the ledger (script 24 deletes test rows of it on a database that never had containers), nor from the
-- ledger here: only this script's procedures write these tables.
IF OBJECT_ID(N'inventory.FifoLayers', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.FifoLayers
    (
        Id           INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_FifoLayers PRIMARY KEY,
        ItemId       INT           NOT NULL CONSTRAINT FK_FifoLayers_Item      REFERENCES inventory.Items (Id),
        WarehouseId  INT           NOT NULL CONSTRAINT FK_FifoLayers_Warehouse REFERENCES masterdata.Warehouses (Id),
        MovementId   BIGINT        NOT NULL,
        LayerDate    DATETIME2(3)  NOT NULL,          -- when the pieces first came in (a transfer keeps it)
        QtyIn        INT           NOT NULL,
        QtyRemaining INT           NOT NULL,
        UnitCostBase DECIMAL(18,6) NOT NULL,
        CONSTRAINT CK_FifoLayers_Qty CHECK (QtyIn > 0 AND QtyRemaining >= 0 AND QtyRemaining <= QtyIn)
    );
    CREATE INDEX IX_FifoLayers_ItemWarehouse ON inventory.FifoLayers (ItemId, WarehouseId, LayerDate, Id) INCLUDE (QtyRemaining, UnitCostBase);
    CREATE INDEX IX_FifoLayers_Movement ON inventory.FifoLayers (MovementId);
    PRINT 'Created inventory.FifoLayers';
END
GO

-- What each out took of which layer. LayerId NULL: pieces that were not there (sold before they came in), at the newest
-- known cost until the next receipt covers them.
IF OBJECT_ID(N'inventory.FifoConsumptions', N'U') IS NULL
BEGIN
    CREATE TABLE inventory.FifoConsumptions
    (
        Id           INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_FifoConsumptions PRIMARY KEY,
        LayerId      INT           NULL     CONSTRAINT FK_FifoConsumptions_Layer     REFERENCES inventory.FifoLayers (Id),
        MovementId   BIGINT        NOT NULL,          -- the ledger row of the out
        ItemId       INT           NOT NULL CONSTRAINT FK_FifoConsumptions_Item      REFERENCES inventory.Items (Id),
        WarehouseId  INT           NOT NULL CONSTRAINT FK_FifoConsumptions_Warehouse REFERENCES masterdata.Warehouses (Id),
        Qty          INT           NOT NULL CONSTRAINT CK_FifoConsumptions_Qty CHECK (Qty > 0),
        UnitCostBase DECIMAL(18,6) NOT NULL
    );
    CREATE INDEX IX_FifoConsumptions_Movement ON inventory.FifoConsumptions (MovementId) INCLUDE (LayerId, Qty, UnitCostBase);
    CREATE INDEX IX_FifoConsumptions_Layer ON inventory.FifoConsumptions (LayerId);
    CREATE INDEX IX_FifoConsumptions_ItemWarehouse ON inventory.FifoConsumptions (ItemId, WarehouseId, LayerId);
    PRINT 'Created inventory.FifoConsumptions';
END
GO

IF TYPE_ID(N'inventory.tvp_FifoLine') IS NULL
    CREATE TYPE inventory.tvp_FifoLine AS TABLE (LineNumber INT NOT NULL PRIMARY KEY, ItemId INT NOT NULL, WarehouseId INT NOT NULL, QuantityBase INT NOT NULL);
GO

-- One row per container of a BIVAC charge: where its piece is taken from (NULL: the container's warehouse) and the cost
-- typed for it (NULL: first in first out).
IF TYPE_ID(N'logistics.tvp_ContainerBivac') IS NULL
    CREATE TYPE logistics.tvp_ContainerBivac AS TABLE (ContainerId INT NOT NULL PRIMARY KEY, WarehouseId INT NULL, CostBase DECIMAL(18,2) NULL);
GO

/* ================================================================== 2. The charge types used so far as BIVAC charges, and the drafts */

-- ONCE: the code BIV was the BIVAC charge type; from now on the tick is (Configuration > Charge Types).
IF NOT EXISTS (SELECT 1 FROM inventory.OneTimeSteps WHERE StepCode = N'124.BivacChargeType')
BEGIN
    BEGIN TRANSACTION;
    UPDATE t SET IsBivac = 1
    FROM purchase.ChargeTypes t
    WHERE t.IsBivac = 0 AND t.IsDeduction = 0
      AND (t.ChargeCode = N'BIV' OR EXISTS (SELECT 1 FROM logistics.ContainerCharges ch WHERE ch.ChargeTypeId = t.Id AND ch.BivacItemId IS NOT NULL));
    DECLARE @Ticked INT = @@ROWCOUNT;
    INSERT INTO inventory.OneTimeSteps (StepCode, DoneAtUtc, Progress, Details)
    VALUES (N'124.BivacChargeType', SYSUTCDATETIME(), @Ticked, N'Charge types used as BIVAC charges so far (code BIV) ticked "BIVAC charge" once.');
    COMMIT TRANSACTION;
    PRINT 'BIVAC charge types ticked once: ' + CAST(@Ticked AS NVARCHAR(10));
END
GO

-- ONCE: the BIVAC drafts entered at a port's cost keep that amount: it counts as typed.
IF NOT EXISTS (SELECT 1 FROM inventory.OneTimeSteps WHERE StepCode = N'124.BivacDraftsTyped')
BEGIN
    BEGIN TRANSACTION;
    UPDATE logistics.ContainerCharges SET BivacCostTyped = 1 WHERE BivacItemId IS NOT NULL AND Status = 1 AND BivacCostTyped = 0;
    DECLARE @Drafts INT = @@ROWCOUNT;
    INSERT INTO inventory.OneTimeSteps (StepCode, DoneAtUtc, Progress, Details)
    VALUES (N'124.BivacDraftsTyped', SYSUTCDATETIME(), @Drafts, N'Draft BIVAC charges entered at a port''s cost: their amounts kept as typed.');
    COMMIT TRANSACTION;
END
GO

/* ================================================================== 3. First in first out: the cost of the next pieces */

-- The cost of a piece nobody has: the newest one known in the warehouse, else of the item anywhere, else its average.
CREATE OR ALTER FUNCTION inventory.fn_Fifo_FallbackCost (@ItemId INT, @WarehouseId INT)
RETURNS DECIMAL(18,6)
AS
BEGIN
    RETURN COALESCE((SELECT TOP (1) UnitCostBase FROM inventory.FifoLayers WHERE ItemId = @ItemId AND WarehouseId = @WarehouseId ORDER BY LayerDate DESC, Id DESC),
                    (SELECT TOP (1) UnitCostBase FROM inventory.FifoLayers WHERE ItemId = @ItemId ORDER BY LayerDate DESC, Id DESC),
                    (SELECT AverageCost FROM inventory.Items WHERE Id = @ItemId), 0);
END
GO

-- WHAT THE NEXT @QtyBase PIECES OF A WAREHOUSE COST, after skipping the @SkipBase older ones (taken by the lines or the
-- containers before this one). UnitCostBase = their weighted cost (a piece that is not there at the newest known cost);
-- CoveredBase = how many are there, AvailableBase = all that is left in the warehouse, OldestDate = when the first came in.
CREATE OR ALTER FUNCTION inventory.fn_Fifo_Cost (@ItemId INT, @WarehouseId INT, @SkipBase INT, @QtyBase INT)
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

-- The average cost of a BIVAC item: that of the pieces left, in every warehouse; none left: the newest one's. No row for
-- an item that never had a layer.
CREATE OR ALTER FUNCTION inventory.fn_Fifo_Average (@ItemId INT)
RETURNS TABLE
AS
RETURN
    SELECT AverageCost = CAST(COALESCE(SUM(l.QtyRemaining * l.UnitCostBase) / NULLIF(SUM(l.QtyRemaining), 0),
                                       (SELECT TOP (1) n.UnitCostBase FROM inventory.FifoLayers n WHERE n.ItemId = @ItemId ORDER BY n.LayerDate DESC, n.Id DESC)) AS DECIMAL(18,6))
    FROM inventory.FifoLayers l
    WHERE l.ItemId = @ItemId
    HAVING COUNT(*) > 0;
GO

-- What the lines of a BIVAC Out would cost now, first in first out (the page asks as the lines are typed): lines of the same
-- item and warehouse take one after the other. An item that is not a BIVAC item: its average.
CREATE OR ALTER PROCEDURE inventory.usp_Fifo_Costs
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

/* ================================================================== 4. First in first out: keeping the pieces */

-- One BIVAC item is moved by one document at a time: whoever reads or writes its pieces holds this lock until the commit.
CREATE OR ALTER PROCEDURE inventory.usp_Fifo_Lock
    @ItemId INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Resource NVARCHAR(60) = N'inventory.Fifo.' + CAST(@ItemId AS NVARCHAR(10)), @Got INT;
    EXEC @Got = sp_getapplock @Resource = @Resource, @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 30000;
    IF @Got < 0
    BEGIN
        DECLARE @Msg NVARCHAR(400) = N'Another document is moving the stock of ' + ISNULL((SELECT ItemCode FROM inventory.Items WHERE Id = @ItemId), N'this item') + N'. Try again in a moment.';
        THROW 62010, @Msg, 1;
    END
END
GO

-- ONE LEDGER ROW OF A BIVAC ITEM, applied to its pieces. Called for each row by the trigger (as it is written) and by the
-- rebuild (in the order of the dates), under usp_Fifo_Lock.
CREATE OR ALTER PROCEDURE inventory.usp_Fifo_ApplyMovement
    @MovementId BIGINT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @ItemId INT, @WarehouseId INT, @Qty INT, @Cost DECIMAL(18,6), @Date DATETIME2(3), @IsReversal BIT, @Family NVARCHAR(20), @Type NVARCHAR(20),
            @DocumentId INT, @LineId INT, @Number NVARCHAR(30), @Reason NVARCHAR(20), @Expiry DATE, @Msg NVARCHAR(400);
    SELECT @ItemId = ItemId, @WarehouseId = WarehouseId, @Qty = QuantityBase, @Cost = UnitCostBase, @Date = MovementDate, @IsReversal = IsReversal,
           @Family = DocumentFamily, @Type = DocumentTypeCode, @DocumentId = DocumentId, @LineId = DocumentLineId, @Number = DocumentNumber,
           @Reason = ReasonCode, @Expiry = ExpiryDate
    FROM inventory.StockMovements WHERE Id = @MovementId;
    IF @ItemId IS NULL RETURN;

    -- THE ROW A REVERSAL UNDOES: every cancel copies the document's own rows with the opposite quantity. Not found (its
    -- pieces were never followed): an ordinary in or out.
    DECLARE @Original BIGINT = NULL;
    IF @IsReversal = 1
        SELECT TOP (1) @Original = m.Id
        FROM inventory.StockMovements m
        WHERE m.DocumentFamily = @Family AND m.DocumentId = @DocumentId AND m.DocumentTypeCode = @Type AND m.DocumentLineId = @LineId
          AND m.DocumentNumber = @Number AND m.IsReversal = 0 AND m.ItemId = @ItemId AND m.WarehouseId = @WarehouseId AND m.QuantityBase = -@Qty
          AND ISNULL(m.ReasonCode, N'') = ISNULL(@Reason, N'') AND ISNULL(m.ExpiryDate, '19000101') = ISNULL(@Expiry, '19000101')
          AND (EXISTS (SELECT 1 FROM inventory.FifoLayers l WHERE l.MovementId = m.Id)
               OR EXISTS (SELECT 1 FROM inventory.FifoConsumptions c WHERE c.MovementId = m.Id))
        ORDER BY m.Id DESC;

    IF @Original IS NOT NULL AND @Qty > 0
    BEGIN
        /* ---- a cancelled out: its pieces go back to the layers they came from */
        UPDATE l SET QtyRemaining = l.QtyRemaining + c.Qty
        FROM inventory.FifoLayers l
        INNER JOIN (SELECT LayerId, Qty = SUM(Qty) FROM inventory.FifoConsumptions WHERE MovementId = @Original AND LayerId IS NOT NULL GROUP BY LayerId) c ON c.LayerId = l.Id;
        DELETE FROM inventory.FifoConsumptions WHERE MovementId = @Original;
    END
    ELSE IF @Original IS NOT NULL
    BEGIN
        /* ---- a cancelled in: only while all its pieces are still there */
        DECLARE @Used INT = (SELECT SUM(QtyIn - QtyRemaining) FROM inventory.FifoLayers WHERE MovementId = @Original);
        IF @Used > 0
        BEGIN
            SET @Msg = N'Cannot cancel: ' + CAST(@Used AS NVARCHAR(10)) + N' of the ' + CAST(-@Qty AS NVARCHAR(10)) + N' pcs of '
                     + (SELECT ItemCode FROM inventory.Items WHERE Id = @ItemId) + N' this document brought into '
                     + (SELECT WarehouseCode FROM masterdata.Warehouses WHERE Id = @WarehouseId)
                     + N' were already taken out (first in first out). Cancel what took them first.';
            THROW 62018, @Msg, 1;
        END
        DELETE FROM inventory.FifoLayers WHERE MovementId = @Original;
    END
    ELSE IF @Qty < 0
    BEGIN
        /* ---- an out: the oldest pieces of the warehouse; a transfer receipt first takes what ITS dispatch put on the way */
        DECLARE @Need INT = -@Qty, @DispatchLine INT = NULL;
        IF @Family = N'Transfer' AND @Type = N'TRR'
            SET @DispatchLine = (SELECT DispatchLineId FROM inventory.TransferPostingLines WHERE Id = @LineId);

        INSERT INTO inventory.FifoConsumptions (LayerId, MovementId, ItemId, WarehouseId, Qty, UnitCostBase)
        SELECT x.Id, @MovementId, @ItemId, @WarehouseId,
               CASE WHEN x.Upto > @Need THEN x.QtyRemaining - (x.Upto - @Need) ELSE x.QtyRemaining END, x.UnitCostBase
        FROM (SELECT l.Id, l.QtyRemaining, l.UnitCostBase,
                     Upto = SUM(l.QtyRemaining) OVER (ORDER BY CASE WHEN d.Id IS NOT NULL THEN 0 ELSE 1 END, l.LayerDate, l.Id ROWS UNBOUNDED PRECEDING)
              FROM inventory.FifoLayers l
              LEFT JOIN inventory.StockMovements d ON @DispatchLine IS NOT NULL AND d.Id = l.MovementId
                                                  AND d.DocumentFamily = N'Transfer' AND d.DocumentTypeCode = N'TRD' AND d.DocumentLineId = @DispatchLine
              WHERE l.ItemId = @ItemId AND l.WarehouseId = @WarehouseId AND l.QtyRemaining > 0) x
        WHERE x.Upto - x.QtyRemaining < @Need;

        UPDATE l SET QtyRemaining = l.QtyRemaining - c.Qty
        FROM inventory.FifoLayers l INNER JOIN inventory.FifoConsumptions c ON c.LayerId = l.Id
        WHERE c.MovementId = @MovementId;

        -- the pieces that were not there (a sale before its receipt): the newest known cost, until the next in covers them
        DECLARE @Missing INT = @Need - ISNULL((SELECT SUM(Qty) FROM inventory.FifoConsumptions WHERE MovementId = @MovementId), 0);
        IF @Missing > 0
            INSERT INTO inventory.FifoConsumptions (LayerId, MovementId, ItemId, WarehouseId, Qty, UnitCostBase)
            VALUES (NULL, @MovementId, @ItemId, @WarehouseId, @Missing, inventory.fn_Fifo_FallbackCost(@ItemId, @WarehouseId));

        UPDATE inventory.StockMovements
        SET UnitCostBase = (SELECT SUM(c.Qty * c.UnitCostBase) / SUM(c.Qty) FROM inventory.FifoConsumptions c WHERE c.MovementId = @MovementId)
        WHERE Id = @MovementId;
    END
    ELSE
    BEGIN
        /* ---- an in: a layer at its cost; the pieces of a transfer keep the cost and the date they had */
        DECLARE @Pair BIGINT = NULL;
        IF @Family = N'Transfer'
            SELECT TOP (1) @Pair = m.Id
            FROM inventory.StockMovements m
            WHERE m.DocumentFamily = @Family AND m.DocumentId = @DocumentId AND m.DocumentTypeCode = @Type AND m.DocumentLineId = @LineId
              AND m.IsReversal = @IsReversal AND m.ItemId = @ItemId AND m.QuantityBase = -@Qty AND ISNULL(m.ReasonCode, N'') = ISNULL(@Reason, N'')
              AND ISNULL(m.ExpiryDate, '19000101') = ISNULL(@Expiry, '19000101')
              AND EXISTS (SELECT 1 FROM inventory.FifoConsumptions c WHERE c.MovementId = m.Id)
            ORDER BY m.Id DESC;

        IF @Pair IS NOT NULL
        BEGIN
            INSERT INTO inventory.FifoLayers (ItemId, WarehouseId, MovementId, LayerDate, QtyIn, QtyRemaining, UnitCostBase)
            SELECT @ItemId, @WarehouseId, @MovementId, ISNULL(l.LayerDate, @Date), c.Qty, c.Qty, c.UnitCostBase
            FROM inventory.FifoConsumptions c
            LEFT JOIN inventory.FifoLayers l ON l.Id = c.LayerId
            WHERE c.MovementId = @Pair
            ORDER BY ISNULL(l.LayerDate, @Date), c.Id;
            UPDATE inventory.StockMovements SET UnitCostBase = (SELECT UnitCostBase FROM inventory.StockMovements WHERE Id = @Pair) WHERE Id = @MovementId;
        END
        ELSE
        BEGIN
            SET @Cost = COALESCE(@Cost, inventory.fn_AverageCost(@ItemId), 0);
            INSERT INTO inventory.FifoLayers (ItemId, WarehouseId, MovementId, LayerDate, QtyIn, QtyRemaining, UnitCostBase)
            VALUES (@ItemId, @WarehouseId, @MovementId, @Date, @Qty, @Qty, @Cost);
            UPDATE inventory.StockMovements SET UnitCostBase = @Cost WHERE Id = @MovementId AND UnitCostBase IS NULL;
        END
    END

    /* ---- pieces that left before they were there take the ones that just came in (or back) */
    IF @Qty > 0 AND EXISTS (SELECT 1 FROM inventory.FifoConsumptions WHERE ItemId = @ItemId AND WarehouseId = @WarehouseId AND LayerId IS NULL)
    BEGIN
        DECLARE @CId INT, @CQty INT, @CMovement BIGINT, @LId INT, @LQty INT, @LCost DECIMAL(18,6), @Take INT;
        WHILE 1 = 1
        BEGIN
            SELECT @CId = NULL, @LId = NULL;
            SELECT TOP (1) @CId = Id, @CQty = Qty, @CMovement = MovementId FROM inventory.FifoConsumptions
            WHERE ItemId = @ItemId AND WarehouseId = @WarehouseId AND LayerId IS NULL ORDER BY Id;
            SELECT TOP (1) @LId = Id, @LQty = QtyRemaining, @LCost = UnitCostBase FROM inventory.FifoLayers
            WHERE ItemId = @ItemId AND WarehouseId = @WarehouseId AND QtyRemaining > 0 ORDER BY LayerDate, Id;
            IF @CId IS NULL OR @LId IS NULL BREAK;

            SET @Take = CASE WHEN @CQty < @LQty THEN @CQty ELSE @LQty END;
            UPDATE inventory.FifoLayers SET QtyRemaining = QtyRemaining - @Take WHERE Id = @LId;
            IF @Take = @CQty
                UPDATE inventory.FifoConsumptions SET LayerId = @LId, UnitCostBase = @LCost WHERE Id = @CId;
            ELSE
            BEGIN
                UPDATE inventory.FifoConsumptions SET Qty = Qty - @Take WHERE Id = @CId;
                INSERT INTO inventory.FifoConsumptions (LayerId, MovementId, ItemId, WarehouseId, Qty, UnitCostBase)
                VALUES (@LId, @CMovement, @ItemId, @WarehouseId, @Take, @LCost);
            END
            UPDATE inventory.StockMovements
            SET UnitCostBase = (SELECT SUM(c.Qty * c.UnitCostBase) / SUM(c.Qty) FROM inventory.FifoConsumptions c WHERE c.MovementId = @CMovement)
            WHERE Id = @CMovement;
        END
    END
END
GO

-- THE PIECES OF ONE BIVAC ITEM WORKED OUT AGAIN FROM ITS WHOLE HISTORY: when the item becomes a BIVAC item, and once for
-- the items that were BIVAC items before this script. The cancelled documents (their rows and their reversals) are left
-- out, as usp_Item_RebuildCosts; the rest in the order of the dates. The outs' ledger rows get the cost of their pieces.
CREATE OR ALTER PROCEDURE inventory.usp_Fifo_Rebuild
    @ItemId INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Own BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END, @Mov BIGINT;
    BEGIN TRY
        IF @Own = 1 BEGIN TRANSACTION;
        EXEC inventory.usp_Fifo_Lock @ItemId;

        DELETE FROM inventory.FifoConsumptions WHERE ItemId = @ItemId;
        DELETE FROM inventory.FifoLayers WHERE ItemId = @ItemId;

        DECLARE history CURSOR LOCAL STATIC READ_ONLY FORWARD_ONLY FOR
            SELECT m.Id
            FROM inventory.StockMovements m
            WHERE m.ItemId = @ItemId
              AND NOT EXISTS (SELECT 1 FROM inventory.StockMovements r
                              WHERE r.DocumentFamily = m.DocumentFamily AND r.DocumentTypeCode = m.DocumentTypeCode AND r.DocumentId = m.DocumentId
                                AND r.IsReversal = 1 AND (m.DocumentTypeCode <> N'CNT' OR r.DocumentNumber = m.DocumentNumber))
            ORDER BY m.MovementDate, MIN(m.Id) OVER (PARTITION BY m.DocumentFamily, m.DocumentTypeCode, m.DocumentId),
                     CASE WHEN m.QuantityBase < 0 THEN 0 ELSE 1 END, m.Id;
        OPEN history;
        FETCH NEXT FROM history INTO @Mov;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC inventory.usp_Fifo_ApplyMovement @Mov;
            FETCH NEXT FROM history INTO @Mov;
        END
        CLOSE history; DEALLOCATE history;

        UPDATE i SET AverageCost = f.AverageCost
        FROM inventory.Items i CROSS APPLY inventory.fn_Fifo_Average(i.Id) f
        WHERE i.Id = @ItemId AND i.AverageCost <> f.AverageCost;

        IF @Own = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @Own = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

-- THE NET UNDER EVERY DOCUMENT THAT MOVES A BIVAC ITEM, whatever wrote it. The first statement leaves at once when no row
-- is a BIVAC item's (one primary-key seek per distinct item: the row the foreign key already reads). It updates the cost of
-- the rows just written, never their quantity; AFTER INSERT only, so it never fires itself.
CREATE OR ALTER TRIGGER inventory.TR_StockMovements_Fifo
ON inventory.StockMovements
AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM (SELECT DISTINCT ItemId FROM inserted) x
                   INNER JOIN inventory.Items i WITH (FORCESEEK) ON i.Id = x.ItemId WHERE i.IsBivac = 1)
        RETURN;

    DECLARE @Items TABLE (ItemId INT NOT NULL PRIMARY KEY);
    INSERT INTO @Items (ItemId)
    SELECT x.ItemId FROM (SELECT DISTINCT ItemId FROM inserted) x
    INNER JOIN inventory.Items i WITH (FORCESEEK) ON i.Id = x.ItemId WHERE i.IsBivac = 1;

    DECLARE @ItemId INT = (SELECT MIN(ItemId) FROM @Items), @Mov BIGINT;
    WHILE @ItemId IS NOT NULL
    BEGIN
        EXEC inventory.usp_Fifo_Lock @ItemId;

        -- the outs first: the in of a transfer takes the pieces its out gave up
        SET @Mov = NULL;
        DECLARE movs CURSOR LOCAL STATIC READ_ONLY FORWARD_ONLY FOR
            SELECT Id FROM inserted WHERE ItemId = @ItemId ORDER BY CASE WHEN QuantityBase < 0 THEN 0 ELSE 1 END, Id;
        OPEN movs;
        FETCH NEXT FROM movs INTO @Mov;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC inventory.usp_Fifo_ApplyMovement @Mov;
            FETCH NEXT FROM movs INTO @Mov;
        END
        CLOSE movs; DEALLOCATE movs;

        UPDATE i SET AverageCost = f.AverageCost
        FROM inventory.Items i CROSS APPLY inventory.fn_Fifo_Average(i.Id) f
        WHERE i.Id = @ItemId AND i.AverageCost <> f.AverageCost;

        SET @ItemId = (SELECT MIN(ItemId) FROM @Items WHERE ItemId > @ItemId);
    END
END
GO

/* ================================================================== 5. Inventory In / Out / BIVAC Out: save, post, read */

-- Re-created (124) from the body of script 94: + a BIVAC item's out line is costed first in first out, and on a BIVAC Out a
-- cost sent with the line is typed and kept. Only the INSERT of the lines changes (and the two lines before it that read
-- the document type); every other statement is script 94's word for word.

CREATE OR ALTER PROCEDURE inventory.usp_StockDocument_Save
    @Id               INT            = NULL,   -- NULL = create
    @DocumentTypeCode NVARCHAR(20),
    @DocumentDate     DATE,
    @BranchId         INT,
    @WarehouseId      INT = NULL,
    @ReasonId         INT            = NULL,
    @ReferenceNo      NVARCHAR(100)  = NULL,
    @Notes            NVARCHAR(1000) = NULL,
    @Lines            inventory.tvp_StockDocumentLine READONLY,
    @RowVersion       BINARY(8)      = NULL,
    @UserId           INT            = NULL,
    @NewId            INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* The warehouse lives on the LINES. The header keeps one so that document lists, filters,
       reports and exports still have a warehouse to show; when the caller does not send one it is
       taken from the first line. */
    IF @WarehouseId IS NULL
        SELECT TOP (1) @WarehouseId = WarehouseId FROM @Lines ORDER BY LineNumber;

    SET @ReferenceNo = NULLIF(LTRIM(RTRIM(@ReferenceNo)), N'');
    SET @Notes = NULLIF(LTRIM(RTRIM(@Notes)), N'');

    DECLARE @TypeId INT, @Direction SMALLINT, @CurrencyId INT;
    EXEC inventory.usp_StockDocument_ValidateInput @DocumentTypeCode, @DocumentDate, @BranchId, @WarehouseId, @ReasonId, @Lines,
         @TypeId OUTPUT, @Direction OUTPUT, @CurrencyId OUTPUT;
    -- (124) a BIVAC Out (the type that holds BIVAC items only) is the one out whose cost may be typed
    DECLARE @CostTypable BIT = CASE WHEN @Direction = -1 AND EXISTS (SELECT 1 FROM inventory.DocumentTypes WHERE Id = @TypeId AND BivacItemsOnly = 1) THEN 1 ELSE 0 END;
    IF @CostTypable = 1 AND EXISTS (SELECT 1 FROM @Lines WHERE UnitCost < 0)
        THROW 62000, 'The cost cannot be negative.', 1;

    IF @Id IS NOT NULL
    BEGIN
        DECLARE @Status TINYINT = (SELECT Status FROM inventory.StockDocuments WHERE Id = @Id);
        IF @Status IS NULL THROW 62006, 'Document not found.', 1;
        IF @Status <> 1 THROW 62005, 'Only draft documents can be edited.', 1;
        IF @RowVersion IS NOT NULL AND NOT EXISTS (SELECT 1 FROM inventory.StockDocuments WHERE Id = @Id AND RowVersion = @RowVersion)
            THROW 62004, 'This document was modified by another user. Reload the page and try again.', 1;
        IF EXISTS (SELECT 1 FROM inventory.StockDocuments WHERE Id = @Id AND DocumentTypeId <> @TypeId)
            THROW 62000, 'The document type cannot be changed.', 1;
    END

    BEGIN TRY
        BEGIN TRANSACTION;

        IF @Id IS NULL
        BEGIN
            DECLARE @Number NVARCHAR(30) = NULL;
            IF EXISTS (SELECT 1 FROM inventory.DocumentTypes WHERE Id = @TypeId AND NumberOnPost = 0)
                EXEC inventory.usp_DocumentType_NextNumber @DocumentTypeCode, @Number OUTPUT, @BranchId;

            INSERT INTO inventory.StockDocuments (DocumentTypeId, DocumentNumber, DocumentDate, BranchId, WarehouseId, ReasonId,
                                                  ReferenceNo, CurrencyId, ExchangeRate, Notes, Status, CreatedBy)
            VALUES (@TypeId, @Number, @DocumentDate, @BranchId, @WarehouseId, @ReasonId, @ReferenceNo, @CurrencyId, 1, @Notes, 1, @UserId);
            SET @Id = SCOPE_IDENTITY();

            INSERT INTO inventory.StockDocumentAudit (DocumentId, Action, Details, UserId)
            VALUES (@Id, N'Created', ISNULL(N'Draft ' + @Number, N'Draft (number assigned on posting)'), @UserId);
        END
        ELSE
        BEGIN
            UPDATE inventory.StockDocuments
            SET DocumentDate = @DocumentDate, BranchId = @BranchId, WarehouseId = @WarehouseId, ReasonId = @ReasonId,
                ReferenceNo = @ReferenceNo, Notes = @Notes, UpdatedAtUtc = SYSUTCDATETIME(), UpdatedBy = @UserId
            WHERE Id = @Id;

            DELETE FROM inventory.StockDocumentLines WHERE DocumentId = @Id;

            INSERT INTO inventory.StockDocumentAudit (DocumentId, Action, Details, UserId)
            VALUES (@Id, N'Updated', N'Header and ' + CAST((SELECT COUNT(*) FROM @Lines) AS NVARCHAR(10)) + N' line(s) saved', @UserId);
        END

        -- Lines: each line carries its OWN warehouse; Out documents take the item's moving average cost (per unit).
        -- (94) A LINE WITHOUT A COST on an In - a reader who may not see item costs, a type whose cost cannot be typed, an
        --      import row without one - takes the item's last cost (when it is not 0), else its average (else 0), per
        --      unit of the line: the default the page proposes. It took 0. The API keeps a saved line's own cost by
        --      sending it back; a NULL here always means "the item's cost".
        -- (124) A BIVAC ITEM LEAVES FIRST IN FIRST OUT: its out line takes the cost of the oldest pieces of its warehouse
        --       (lines of the same item and warehouse one after the other), as a proposal: the posting takes the real
        --       pieces. On a BIVAC Out a cost sent with the line is a TYPED cost and is kept (CostTyped); on any other
        --       out it is not read, as before.
        INSERT INTO inventory.StockDocumentLines (DocumentId, LineNumber, ItemId, ItemUnitId, WarehouseId, ExpiryDate, Quantity, PackingFormula, UnitCost, Notes,
                                                  CostTyped, FifoUnitCost)
        SELECT @Id, l.LineNumber, l.ItemId, l.ItemUnitId, l.WarehouseId, l.ExpiryDate, l.Quantity, iu.PackingFormula,
               CASE WHEN @Direction = -1 AND i.IsBivac = 1 AND @CostTypable = 1 AND l.UnitCost IS NOT NULL THEN l.UnitCost
                    WHEN @Direction = -1 AND i.IsBivac = 1 THEN ROUND(f.UnitCostBase * iu.PackingFormula, 4)
                    WHEN @Direction = -1 THEN ISNULL(inventory.fn_AverageCost(l.ItemId), 0) * iu.PackingFormula
                    ELSE ISNULL(l.UnitCost, ROUND(COALESCE(NULLIF(i.LastCost, 0), i.AverageCost, 0) * iu.PackingFormula, 4)) END,
               NULLIF(LTRIM(RTRIM(l.Notes)), N''),
               CASE WHEN @Direction = -1 AND i.IsBivac = 1 AND @CostTypable = 1 AND l.UnitCost IS NOT NULL THEN 1 ELSE 0 END,
               CASE WHEN @Direction = -1 AND i.IsBivac = 1 THEN ROUND(f.UnitCostBase * iu.PackingFormula, 4) END
        FROM (SELECT x.*, Skipped = ISNULL(SUM(x.Quantity * u.PackingFormula) OVER (PARTITION BY x.ItemId, x.WarehouseId ORDER BY x.LineNumber
                                                                                   ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
              FROM @Lines x INNER JOIN inventory.ItemUnits u ON u.Id = x.ItemUnitId) l
        INNER JOIN inventory.ItemUnits iu ON iu.Id = l.ItemUnitId
        INNER JOIN inventory.Items i      ON i.Id = l.ItemId
        OUTER APPLY (SELECT c.UnitCostBase FROM inventory.fn_Fifo_Cost(l.ItemId, l.WarehouseId, l.Skipped, l.Quantity * iu.PackingFormula) c
                     WHERE @Direction = -1 AND i.IsBivac = 1) f;

        UPDATE d SET TotalItems = x.Items, TotalQuantity = x.Qty, TotalCost = x.Cost
        FROM inventory.StockDocuments d
        CROSS APPLY (SELECT COUNT(*) AS Items, ISNULL(SUM(QuantityBase), 0) AS Qty, ISNULL(SUM(LineTotal), 0) AS Cost
                     FROM inventory.StockDocumentLines WHERE DocumentId = @Id) x
        WHERE d.Id = @Id;

        SET @NewId = @Id;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

-- Re-created (124) from the body of script 72: + the BIVAC items of the document are locked before the stock check, the
-- average is no longer written on a BIVAC item's out line, and after the ledger rows are written such a line reads the
-- cost of the pieces it took. Nothing else changes.

CREATE OR ALTER PROCEDURE inventory.usp_StockDocument_Post
    @Id         INT,
    @RowVersion BINARY(8) = NULL,
    @UserId     INT       = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @Status TINYINT, @TypeCode NVARCHAR(20), @Direction SMALLINT, @Number NVARCHAR(30), @DocumentDate DATE, @BranchId INT, @ReasonCode NVARCHAR(20);
        DECLARE @BivacOnly BIT, @TypeName NVARCHAR(100);   -- (66)

        SELECT @Status = d.Status, @TypeCode = dt.Code, @Direction = dt.StockDirection, @Number = d.DocumentNumber,
               @DocumentDate = d.DocumentDate, @BranchId = d.BranchId, @ReasonCode = r.ReasonCode,
               @BivacOnly = dt.BivacItemsOnly, @TypeName = dt.Name   -- (66)
        FROM inventory.StockDocuments d WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN inventory.DocumentTypes dt ON dt.Id = d.DocumentTypeId
        LEFT  JOIN inventory.StockReasons r ON r.Id = d.ReasonId
        WHERE d.Id = @Id;

        IF @Status IS NULL THROW 62006, 'Document not found.', 1;
        IF @Status <> 1 THROW 62010, 'Only draft documents can be posted.', 1;
        IF @RowVersion IS NOT NULL AND NOT EXISTS (SELECT 1 FROM inventory.StockDocuments WHERE Id = @Id AND RowVersion = @RowVersion)
            THROW 62004, 'This document was modified by another user. Reload the page and try again.', 1;
        IF NOT EXISTS (SELECT 1 FROM inventory.StockDocumentLines WHERE DocumentId = @Id)
            THROW 62009, 'The document has no lines. Add at least one item before posting.', 1;

        DECLARE @Msg NVARCHAR(400);
        SELECT TOP (1) @Msg =
            CASE WHEN i.IsActive = 0 THEN N'Line ' + CAST(l.LineNumber AS NVARCHAR(10)) + N': item ' + i.ItemCode + N' is inactive.'
                 -- (66) again at posting: the item may have been un-flagged since the draft was saved
                 WHEN @BivacOnly = 1 AND i.IsBivac = 0 THEN N'Line ' + CAST(l.LineNumber AS NVARCHAR(10)) + N': ' + i.ItemCode
                      + N' is not a BIVAC item. A ' + @TypeName + N' holds BIVAC items only.'
                 WHEN w.IsActive = 0 THEN N'Line ' + CAST(l.LineNumber AS NVARCHAR(10)) + N': warehouse ' + w.WarehouseCode + N' is inactive.' END
        FROM inventory.StockDocumentLines l
        INNER JOIN inventory.Items i ON i.Id = l.ItemId
        INNER JOIN masterdata.Warehouses w ON w.Id = l.WarehouseId
        WHERE l.DocumentId = @Id AND (i.IsActive = 0 OR (@BivacOnly = 1 AND i.IsBivac = 0) OR w.IsActive = 0)
        ORDER BY l.LineNumber;
        IF @Msg IS NOT NULL THROW 62000, @Msg, 1;

        -- A parent warehouse holds no stock of its own: a line takes a warehouse at the bottom of the tree (script 70).
        SELECT TOP (1) @Msg = N'Line ' + CAST(l.LineNumber AS NVARCHAR(10)) + N': warehouse ' + w.WarehouseCode + N' has warehouses under it. Choose one of those: stock is kept only in the warehouses at the bottom of the tree.'
        FROM inventory.StockDocumentLines l
        INNER JOIN masterdata.Warehouses w ON w.Id = l.WarehouseId
        WHERE l.DocumentId = @Id AND masterdata.fn_Warehouse_IsLeaf(w.Id) = 0
        ORDER BY l.LineNumber;
        IF @Msg IS NOT NULL THROW 62000, @Msg, 1;

        -- (124) ONE DOCUMENT AT A TIME MOVES A BIVAC ITEM: held before the stock check, so the pieces counted are the pieces
        --       taken (in the order of the items' ids; the ledger trigger asks for the same locks again).
        DECLARE @FifoItem INT = (SELECT MIN(l.ItemId) FROM inventory.StockDocumentLines l INNER JOIN inventory.Items i ON i.Id = l.ItemId
                                 WHERE l.DocumentId = @Id AND i.IsBivac = 1);
        WHILE @FifoItem IS NOT NULL
        BEGIN
            EXEC inventory.usp_Fifo_Lock @FifoItem;
            SET @FifoItem = (SELECT MIN(l.ItemId) FROM inventory.StockDocumentLines l INNER JOIN inventory.Items i ON i.Id = l.ItemId
                             WHERE l.DocumentId = @Id AND i.IsBivac = 1 AND l.ItemId > @FifoItem);
        END

        IF @Direction = -1
        BEGIN
            -- (124) the average for every item but a BIVAC item, whose cost is read back from the pieces it takes (below)
            UPDATE l SET UnitCost = ISNULL(inventory.fn_AverageCost(l.ItemId), 0) * l.PackingFormula, CostTyped = 0
            FROM inventory.StockDocumentLines l INNER JOIN inventory.Items i ON i.Id = l.ItemId
            WHERE l.DocumentId = @Id AND i.IsBivac = 0;

            SELECT TOP (1) @Msg = N'Insufficient stock for ' + i.ItemCode + N' in ' + w.WarehouseCode + N': available '
                                 + CAST(inventory.fn_StockOnHand(x.ItemId, x.WarehouseId) AS NVARCHAR(20)) + N', required ' + CAST(x.Qty AS NVARCHAR(20)) + N' (base units).'
            FROM (SELECT ItemId, WarehouseId, SUM(QuantityBase) AS Qty FROM inventory.StockDocumentLines WHERE DocumentId = @Id GROUP BY ItemId, WarehouseId) x
            INNER JOIN inventory.Items i ON i.Id = x.ItemId
            INNER JOIN masterdata.Warehouses w ON w.Id = x.WarehouseId
            WHERE x.Qty > inventory.fn_StockOnHand(x.ItemId, x.WarehouseId)
            ORDER BY i.ItemCode;
            IF @Msg IS NOT NULL THROW 62007, @Msg, 1;

            UPDATE d SET TotalCost = x.Cost
            FROM inventory.StockDocuments d
            CROSS APPLY (SELECT ISNULL(SUM(LineTotal), 0) AS Cost FROM inventory.StockDocumentLines WHERE DocumentId = @Id) x
            WHERE d.Id = @Id;
        END

        IF @Number IS NULL
            EXEC inventory.usp_DocumentType_NextNumber @TypeCode, @Number OUTPUT, @BranchId;

        IF @Direction = 1
        BEGIN
            DECLARE @R inventory.tvp_ItemReceipt;
            INSERT INTO @R (ItemId, QuantityBase, UnitCostBase, FobCostBase)
            SELECT l.ItemId, l.QuantityBase, CASE WHEN l.PackingFormula > 0 THEN l.UnitCost / l.PackingFormula ELSE l.UnitCost END, NULL
            FROM inventory.StockDocumentLines l WHERE l.DocumentId = @Id;
            EXEC inventory.usp_Item_ApplyReceipts @R, NULL, @UserId, 0;      -- average yes, last / FOB cost no
        END

        DECLARE @MovementDate DATETIME2(3) =
            DATEADD(SECOND, DATEDIFF(SECOND, CAST(SYSUTCDATETIME() AS DATE), SYSUTCDATETIME()), CAST(@DocumentDate AS DATETIME2(3)));

        INSERT INTO inventory.StockMovements (MovementDate, ItemId, WarehouseId, BranchId, QuantityBase, UnitCostBase,
                                              DocumentFamily, DocumentTypeCode, DocumentId, DocumentLineId, DocumentNumber, ReasonCode, ExpiryDate, CreatedBy)
        SELECT @MovementDate, l.ItemId, l.WarehouseId, w.BranchId, @Direction * l.QuantityBase,
               CASE WHEN l.PackingFormula > 0 THEN l.UnitCost / l.PackingFormula END,
               N'Inventory', @TypeCode, @Id, l.Id, @Number, @ReasonCode, l.ExpiryDate, @UserId
        FROM inventory.StockDocumentLines l
        INNER JOIN masterdata.Warehouses w ON w.Id = l.WarehouseId
        WHERE l.DocumentId = @Id;

        -- (124) A BIVAC ITEM LEFT FIRST IN FIRST OUT: the ledger trigger gave each of its rows the cost of the pieces it
        --       took. The line keeps that cost (FifoUnitCost) and takes it as its own, unless its cost was typed on a
        --       BIVAC Out: then the document says the typed cost, the stock the real one, and the page shows both.
        IF @Direction = -1 AND EXISTS (SELECT 1 FROM inventory.StockDocumentLines l INNER JOIN inventory.Items i ON i.Id = l.ItemId
                                       WHERE l.DocumentId = @Id AND i.IsBivac = 1)
        BEGIN
            UPDATE l
            SET FifoUnitCost = ROUND(m.UnitCostBase * l.PackingFormula, 4),
                UnitCost     = CASE WHEN l.CostTyped = 1 AND @BivacOnly = 1 THEN l.UnitCost ELSE ROUND(m.UnitCostBase * l.PackingFormula, 4) END,
                CostTyped    = CASE WHEN @BivacOnly = 1 THEN l.CostTyped ELSE 0 END
            FROM inventory.StockDocumentLines l
            INNER JOIN inventory.Items i ON i.Id = l.ItemId AND i.IsBivac = 1
            INNER JOIN inventory.StockMovements m ON m.DocumentFamily = N'Inventory' AND m.DocumentId = @Id AND m.DocumentTypeCode = @TypeCode
                                                 AND m.DocumentLineId = l.Id AND m.IsReversal = 0
            WHERE l.DocumentId = @Id;

            UPDATE d SET TotalCost = x.Cost
            FROM inventory.StockDocuments d
            CROSS APPLY (SELECT ISNULL(SUM(LineTotal), 0) AS Cost FROM inventory.StockDocumentLines WHERE DocumentId = @Id) x
            WHERE d.Id = @Id;
        END

        UPDATE inventory.StockDocuments
        SET DocumentNumber = @Number, Status = 2, PostedAtUtc = SYSUTCDATETIME(), PostedBy = @UserId,
            UpdatedAtUtc = SYSUTCDATETIME(), UpdatedBy = @UserId
        WHERE Id = @Id;

        DECLARE @LineCount INT = (SELECT COUNT(*) FROM inventory.StockDocumentLines WHERE DocumentId = @Id);
        INSERT INTO inventory.StockDocumentAudit (DocumentId, Action, Details, UserId)
        VALUES (@Id, N'Posted', N'Posted as ' + @Number + N' - ' + CAST(@LineCount AS NVARCHAR(10)) + N' line(s) written to the stock ledger', @UserId);

        COMMIT TRANSACTION;
        SELECT @Number AS DocumentNumber;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

-- Re-created (124) from the body of script 15: + CostTypable on the header; IsBivac, CostTyped and the first in first out
-- cost on each line. Nothing else changes.

CREATE OR ALTER PROCEDURE inventory.usp_StockDocument_Get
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

/* ================================================================== 6. The item: its average when it is a BIVAC item, and the tick itself */

-- Re-created (124) from the body of script 90: + after the replay a BIVAC item takes the average of the pieces it holds.

CREATE OR ALTER PROCEDURE inventory.usp_Item_RebuildCosts
    @ItemId INT = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Events TABLE (Seq INT IDENTITY(1,1) PRIMARY KEY, ItemId INT, Qty INT, Cost DECIMAL(18,6), Amount DECIMAL(18,2));
    INSERT INTO @Events (ItemId, Qty, Cost, Amount)
    SELECT x.ItemId, x.Qty, x.Cost, x.Amount
    FROM
    (
        SELECT m.ItemId, EventDate = m.MovementDate, Src = 1, SrcId = m.Id, Qty = m.QuantityBase,
               -- (90) A TRANSFER MOVES NO COST: its incoming legs (On the way, the destination) enter at the running average.
               Cost = CASE WHEN m.DocumentFamily = N'Transfer' AND m.QuantityBase > 0 THEN NULL ELSE m.UnitCostBase END,
               Amount = CAST(NULL AS DECIMAL(18,2))
        FROM inventory.StockMovements m
        WHERE (@ItemId IS NULL OR m.ItemId = @ItemId)
          AND NOT EXISTS (SELECT 1 FROM inventory.StockMovements r WHERE r.DocumentFamily = m.DocumentFamily AND r.DocumentTypeCode = m.DocumentTypeCode
                                                                     AND r.DocumentId = m.DocumentId AND r.IsReversal = 1
                                                                     AND (m.DocumentTypeCode <> N'CNT' OR r.DocumentNumber = m.DocumentNumber))
        UNION ALL
        SELECT c.ItemId, c.AdjustmentDate, 2, CAST(c.Id AS INT), 0, NULL, c.AmountBase
        FROM inventory.CostAdjustments c
        WHERE c.Kind = N'Inventory' AND (@ItemId IS NULL OR c.ItemId = @ItemId)
    ) x
    ORDER BY x.ItemId, x.EventDate, x.Src, x.SrcId;

    DECLARE @Result TABLE (ItemId INT PRIMARY KEY, AverageCost DECIMAL(18,6));
    DECLARE @CurItem INT = NULL, @OnHand DECIMAL(18,6) = 0, @Avg DECIMAL(18,6) = 0;
    DECLARE @EItem INT, @EQty INT, @ECost DECIMAL(18,6), @EAmount DECIMAL(18,2);

    DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT ItemId, Qty, Cost, Amount FROM @Events ORDER BY Seq;
    OPEN cur;
    FETCH NEXT FROM cur INTO @EItem, @EQty, @ECost, @EAmount;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @CurItem IS NULL OR @CurItem <> @EItem
        BEGIN
            IF @CurItem IS NOT NULL INSERT INTO @Result (ItemId, AverageCost) VALUES (@CurItem, @Avg);
            SELECT @CurItem = @EItem, @OnHand = 0, @Avg = 0;
        END

        IF @EAmount IS NOT NULL                                   -- inventory value adjustment (LCA)
            SET @Avg = CASE WHEN @OnHand > 0 THEN @Avg + @EAmount / @OnHand ELSE @Avg END;
        ELSE IF @EQty > 0                                         -- receipt
        BEGIN
            SET @Avg = CASE WHEN @OnHand + @EQty > 0 THEN ((CASE WHEN @OnHand > 0 THEN @OnHand ELSE 0 END) * @Avg + @EQty * ISNULL(@ECost, @Avg)) / ((CASE WHEN @OnHand > 0 THEN @OnHand ELSE 0 END) + @EQty) ELSE @Avg END;
            SET @OnHand = @OnHand + @EQty;
        END
        ELSE                                                      -- issue: average unchanged
            SET @OnHand = @OnHand + @EQty;

        FETCH NEXT FROM cur INTO @EItem, @EQty, @ECost, @EAmount;
    END
    CLOSE cur; DEALLOCATE cur;
    IF @CurItem IS NOT NULL INSERT INTO @Result (ItemId, AverageCost) VALUES (@CurItem, @Avg);

    -- Items with no remaining events (everything cancelled) fall back to 0.
    UPDATE i SET AverageCost = ISNULL(r.AverageCost, 0)
    FROM inventory.Items i
    LEFT JOIN @Result r ON r.ItemId = i.Id
    WHERE (@ItemId IS NULL OR i.Id = @ItemId);

    -- (124) A BIVAC ITEM'S AVERAGE IS THAT OF THE PIECES IT STILL HOLDS (first in first out), not the replay's.
    UPDATE i SET AverageCost = f.AverageCost
    FROM inventory.Items i
    CROSS APPLY inventory.fn_Fifo_Average(i.Id) f
    WHERE i.IsBivac = 1 AND (@ItemId IS NULL OR i.Id = @ItemId);

    UPDATE i
    SET LastCost = x.Landed, FobCost = x.Fob, LastSupplierId = x.SupplierId, LastPurchaseAtUtc = x.ReceivedAtUtc
    FROM inventory.Items i
    OUTER APPLY (SELECT TOP (1) r.Landed, r.Fob, r.SupplierId, r.ReceivedAtUtc
                 FROM (-- (65) (a) a local invoice posted before goods receipts (it received its goods when posted)
                       SELECT Landed = l.UnitCostBase, Fob = l.FobCostBase, d.SupplierId, ReceivedAtUtc = d.PostedAtUtc, Tie = l.Id
                       FROM purchase.PurchaseDocumentLines l
                       INNER JOIN purchase.PurchaseDocuments d ON d.Id = l.DocumentId
                       INNER JOIN inventory.DocumentTypes dt ON dt.Id = d.DocumentTypeId
                       WHERE dt.Code = N'PINV' AND d.Status = 2 AND d.ReceiptMode = 1 AND d.UsesGoodsReceipts = 0 AND l.ItemId = i.Id
                       UNION ALL
                       -- (65) (b) a container offloaded before goods receipts (a container received with one is (c))
                       SELECT cl.LandedCostBase, cl.FobCostBase, po.SupplierId, c.OffloadedAtUtc, cl.Id
                       FROM logistics.ContainerLines cl
                       INNER JOIN logistics.Containers c        ON c.Id = cl.ContainerId
                       INNER JOIN purchase.PurchaseDocuments po ON po.Id = cl.PurchaseOrderId
                       CROSS APPLY logistics.fn_Container_ReceivedBy(c.Id) rb
                       WHERE rb.ReceivedBy = N'Offload' AND cl.ItemId = i.Id AND cl.ReceivedQuantityBase > 0
                       UNION ALL
                       -- (65) (c) a posted goods receipt line with pieces; a manual line only once matched to an invoice
                       SELECT CASE WHEN gl.ContainerLineId IS NOT NULL THEN gcl.LandedCostBase ELSE gl.UnitCostBase END,
                              CASE WHEN gl.ContainerLineId IS NOT NULL THEN gcl.FobCostBase ELSE gl.FobCostBase END,
                              gl.SupplierId, g.PostedAtUtc, gl.Id
                       FROM purchase.GoodsReceiptLines gl
                       INNER JOIN purchase.GoodsReceipts g      ON g.Id = gl.GoodsReceiptId AND g.Status = 2
                       LEFT  JOIN logistics.ContainerLines gcl  ON gcl.Id = gl.ContainerLineId
                       WHERE gl.ItemId = i.Id AND gl.QuantityBase > 0
                         -- (79) a line without an order - manual, or from an invoice that does not change item
                         --      costs - counts once matched to an invoice that does: its cost is not a purchase price
                         AND NOT (gl.PoLineId IS NULL
                                  AND (gl.InvoiceLineId IS NULL
                                       OR EXISTS (SELECT 1 FROM purchase.PurchaseDocumentLines p
                                                  INNER JOIN purchase.PurchaseDocuments pd ON pd.Id = p.DocumentId
                                                  WHERE p.Id = gl.InvoiceLineId AND pd.AffectsCost = 0))
                                  AND NOT EXISTS (SELECT 1 FROM purchase.GoodsReceiptInvoiceMatches x
                                                  INNER JOIN purchase.PurchaseDocumentLines p ON p.Id = x.InvoiceLineId
                                                  INNER JOIN purchase.PurchaseDocuments pd    ON pd.Id = p.DocumentId
                                                  WHERE x.GoodsReceiptLineId = gl.Id AND pd.AffectsCost = 1))) r
                 ORDER BY r.ReceivedAtUtc DESC, r.Tie DESC) x
    WHERE (@ItemId IS NULL OR i.Id = @ItemId);
END
GO

-- Re-created (124) from the body of script 90: + ticking or unticking BIVAC Item re-works the item's cost. Nothing else changes.

CREATE OR ALTER PROCEDURE inventory.usp_Item_Update
    @Id                 INT,
    @ItemCode           NVARCHAR(30),
    @ItemName           NVARCHAR(200),
    @BrandId            INT,
    @Model              NVARCHAR(100)  = NULL,
    @ItemFamilyId       INT,
    @CountryOfOrigin    NVARCHAR(2),
    @DefaultWarehouseId INT,
    @Description        NVARCHAR(1000) = NULL,
    @WarrantyMonths     INT            = NULL,
    @MinQuantity        INT            = 0,
    @MaxQuantity        INT            = NULL,
    @IsBivac            BIT            = 0,
    @IsActive           BIT            = 1,
    @RowVersion         BINARY(8)      = NULL,
    @UserId             INT            = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;   -- (124)

    SET @ItemCode        = LTRIM(RTRIM(@ItemCode));
    SET @ItemName        = LTRIM(RTRIM(@ItemName));
    SET @Model           = NULLIF(LTRIM(RTRIM(@Model)), N'');
    SET @CountryOfOrigin = UPPER(LTRIM(RTRIM(@CountryOfOrigin)));
    SET @Description     = NULLIF(LTRIM(RTRIM(@Description)), N'');
    SET @MinQuantity     = ISNULL(@MinQuantity, 0);
    SET @IsBivac         = ISNULL(@IsBivac, 0);
    SET @IsActive        = ISNULL(@IsActive, 1);

    IF NOT EXISTS (SELECT 1 FROM inventory.Items WHERE Id = @Id)
        THROW 56006, 'Item not found.', 1;
    IF @ItemCode IS NULL OR @ItemCode = N'' THROW 56000, 'Item Code is required.', 1;
    IF @ItemName IS NULL OR @ItemName = N'' THROW 56000, 'Item Name is required.', 1;
    IF @CountryOfOrigin IS NULL OR LEN(@CountryOfOrigin) <> 2 OR @CountryOfOrigin LIKE N'%[^A-Z]%'
        THROW 56000, 'Country of Origin is required (2-letter ISO code).', 1;
    IF @WarrantyMonths IS NOT NULL AND @WarrantyMonths < 0 THROW 56000, 'Warranty cannot be negative.', 1;
    IF @MinQuantity < 0 THROW 56000, 'Minimum Quantity cannot be negative.', 1;
    IF @MaxQuantity IS NOT NULL AND @MaxQuantity < @MinQuantity
        THROW 56000, 'Minimum Quantity cannot exceed Maximum Quantity.', 1;

    IF NOT EXISTS (SELECT 1 FROM masterdata.Brands WHERE Id = @BrandId AND IsActive = 1)
        THROW 56008, 'Brand not found or inactive.', 1;
    IF NOT EXISTS (SELECT 1 FROM masterdata.ItemFamilies WHERE Id = @ItemFamilyId AND IsActive = 1)
        THROW 56008, 'Item Family not found or inactive.', 1;
    IF NOT EXISTS (SELECT 1 FROM masterdata.Warehouses WHERE Id = @DefaultWarehouseId AND IsActive = 1)
        THROW 56008, 'Default Warehouse not found or inactive.', 1;
    -- (90) an On the way warehouse holds goods on the road between warehouses: never an item's default
    IF EXISTS (SELECT 1 FROM masterdata.Warehouses WHERE Id = @DefaultWarehouseId AND IsTransit = 1)
        THROW 56008, 'An On the way warehouse cannot be an item''s default warehouse: choose a warehouse where stock is kept.', 1;

    IF EXISTS (SELECT 1 FROM inventory.Items WHERE ItemCode = @ItemCode AND Id <> @Id)
        THROW 56001, 'An item with this Item Code already exists.', 1;

    IF @RowVersion IS NOT NULL AND NOT EXISTS (SELECT 1 FROM inventory.Items WHERE Id = @Id AND RowVersion = @RowVersion)
        THROW 56004, 'This item was modified by another user. Reload the page and try again.', 1;

    -- (124) THE TICK "BIVAC ITEM" DECIDES HOW THE ITEM IS COSTED: ticked, its pieces are worked out from its whole stock
    --       history and it leaves first in first out from then on; unticked, its pieces are forgotten and it goes back
    --       to the company's average, replayed. In one transaction with the change.
    DECLARE @WasBivac BIT = (SELECT IsBivac FROM inventory.Items WHERE Id = @Id);
    DECLARE @Own BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    BEGIN TRY
        IF @Own = 1 BEGIN TRANSACTION;

        UPDATE inventory.Items
        SET ItemCode = @ItemCode, ItemName = @ItemName, BrandId = @BrandId, Model = @Model,
            ItemFamilyId = @ItemFamilyId, CountryOfOrigin = @CountryOfOrigin,
            DefaultWarehouseId = @DefaultWarehouseId, Description = @Description,
            WarrantyMonths = @WarrantyMonths, MinQuantity = @MinQuantity, MaxQuantity = @MaxQuantity,
            IsBivac = @IsBivac, IsActive = @IsActive,
            UpdatedAtUtc = SYSUTCDATETIME(), UpdatedBy = @UserId
        WHERE Id = @Id;

        IF @WasBivac = 0 AND @IsBivac = 1
            EXEC inventory.usp_Fifo_Rebuild @Id;
        ELSE IF @WasBivac = 1 AND @IsBivac = 0
        BEGIN
            EXEC inventory.usp_Fifo_Lock @Id;
            DELETE FROM inventory.FifoConsumptions WHERE ItemId = @Id;
            DELETE FROM inventory.FifoLayers WHERE ItemId = @Id;
            EXEC inventory.usp_Item_RebuildCosts @Id;
        END

        IF @Own = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @Own = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

/* ================================================================== 7. Charge types: the tick "BIVAC charge" */

-- Re-created (124) from the body of script 102: + @IsBivac (last), its two refusals. Nothing else changes.

CREATE OR ALTER PROCEDURE purchase.usp_ChargeType_Save
    @Id                  INT           = NULL,
    @ChargeCode          NVARCHAR(10),
    @ChargeName          NVARCHAR(100),
    @AllocationMethod    NVARCHAR(10),
    @IncludeInLandedCost BIT           = 1,
    @IsRecoverableTax    BIT           = 0,
    @Description         NVARCHAR(500) = NULL,
    @IsActive            BIT           = 1,
    @RowVersion          BINARY(8)     = NULL,
    @UserId              INT           = NULL,
    @NewId               INT OUTPUT,
    @IsDeduction         BIT           = NULL,     -- (102) NULL: 0 on a new type, unchanged on an existing one
    @IsBivac             BIT           = NULL      -- (124) NULL: 0 on a new type, unchanged on an existing one
AS
BEGIN
    SET NOCOUNT ON;
    SET @ChargeCode = UPPER(NULLIF(LTRIM(RTRIM(@ChargeCode)), N''));
    SET @ChargeName = NULLIF(LTRIM(RTRIM(@ChargeName)), N'');
    SET @Description = NULLIF(LTRIM(RTRIM(@Description)), N'');
    IF @ChargeCode IS NULL THROW 68000, 'Charge Code is required.', 1;
    IF @ChargeName IS NULL THROW 68000, 'Charge Name is required.', 1;
    IF @AllocationMethod NOT IN (N'Value', N'Quantity', N'Weight', N'Volume', N'Manual') THROW 68000, 'Allocation method must be Value, Quantity, Weight, Volume or Manual.', 1;
    IF ISNULL(@IsRecoverableTax, 0) = 1 AND ISNULL(@IncludeInLandedCost, 1) = 1 THROW 68000, 'A recoverable tax cannot be included in the landed cost.', 1;
    -- (102) A DEDUCTION LOWERS THE LANDED COST: it is part of it, and never a recoverable tax.
    IF ISNULL(@IsDeduction, 0) = 1 AND (ISNULL(@IncludeInLandedCost, 1) = 0 OR ISNULL(@IsRecoverableTax, 0) = 1)
        THROW 68000, 'A deduction lowers the landed cost: tick "Include in landed cost" and leave "Recoverable tax" off.', 1;
    -- (102) ...and a type already used keeps its sign: its charges were stored as costs (or as deductions).
    IF @Id IS NOT NULL AND @IsDeduction IS NOT NULL
       AND EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @Id AND IsDeduction <> @IsDeduction)
       AND (EXISTS (SELECT 1 FROM logistics.ContainerCharges WHERE ChargeTypeId = @Id)
            OR EXISTS (SELECT 1 FROM purchase.PurchaseCharges WHERE ChargeTypeId = @Id))
        THROW 68005, 'This charge type is already used by charges: whether it is a deduction cannot change. Create another charge type instead.', 1;
    -- (124) A BIVAC CHARGE names a BIVAC item and takes one piece of it out of stock: a cost, never a deduction; and a
    -- type already used keeps what it is (its charges were entered with, or without, their BIVAC item).
    IF ISNULL(@IsBivac, ISNULL((SELECT IsBivac FROM purchase.ChargeTypes WHERE Id = @Id), 0)) = 1
       AND ISNULL(@IsDeduction, ISNULL((SELECT IsDeduction FROM purchase.ChargeTypes WHERE Id = @Id), 0)) = 1
        THROW 68000, 'A BIVAC charge is a cost: it cannot also be a deduction.', 1;
    IF @Id IS NOT NULL AND @IsBivac IS NOT NULL
       AND EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @Id AND IsBivac <> @IsBivac)
       AND (EXISTS (SELECT 1 FROM logistics.ContainerCharges WHERE ChargeTypeId = @Id)
            OR EXISTS (SELECT 1 FROM purchase.PurchaseCharges WHERE ChargeTypeId = @Id))
        THROW 68005, 'This charge type is already used by charges: whether it is a BIVAC charge cannot change. Create another charge type instead.', 1;
    IF EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE ChargeCode = @ChargeCode AND (@Id IS NULL OR Id <> @Id)) THROW 68001, 'This Charge Code already exists.', 1;
    IF EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE ChargeName = @ChargeName AND (@Id IS NULL OR Id <> @Id)) THROW 68002, 'This Charge Name already exists.', 1;

    IF @Id IS NULL
    BEGIN
        INSERT INTO purchase.ChargeTypes (ChargeCode, ChargeName, AllocationMethod, IncludeInLandedCost, IsRecoverableTax, Description, IsActive, CreatedBy, IsDeduction, IsBivac)
        VALUES (@ChargeCode, @ChargeName, @AllocationMethod, ISNULL(@IncludeInLandedCost, 1), ISNULL(@IsRecoverableTax, 0), @Description, ISNULL(@IsActive, 1), @UserId,
                ISNULL(@IsDeduction, 0), ISNULL(@IsBivac, 0));
        SET @NewId = SCOPE_IDENTITY();
    END
    ELSE
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @Id) THROW 68006, 'Charge type not found.', 1;
        IF @RowVersion IS NOT NULL AND NOT EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @Id AND RowVersion = @RowVersion)
            THROW 68004, 'This charge type was modified by another user. Reload the page and try again.', 1;
        UPDATE purchase.ChargeTypes
        SET ChargeCode = @ChargeCode, ChargeName = @ChargeName, AllocationMethod = @AllocationMethod, IncludeInLandedCost = ISNULL(@IncludeInLandedCost, 1),
            IsRecoverableTax = ISNULL(@IsRecoverableTax, 0), Description = @Description, IsActive = ISNULL(@IsActive, 1),
            IsDeduction = ISNULL(@IsDeduction, IsDeduction),
            IsBivac = ISNULL(@IsBivac, IsBivac),
            UpdatedAtUtc = SYSUTCDATETIME(), UpdatedBy = @UserId
        WHERE Id = @Id;
        SET @NewId = @Id;
    END
END
GO

-- Re-created (124) from the body of script 102: + IsBivac.

CREATE OR ALTER PROCEDURE purchase.usp_ChargeType_Search
    @Search              NVARCHAR(100) = NULL,   -- code or name (contains)
    @AllocationMethod    NVARCHAR(10)  = NULL,
    @IncludeInLandedCost BIT           = NULL,   -- "Cost impact" filter
    @IsActive            BIT           = NULL,
    @SortColumn          NVARCHAR(30)  = N'ChargeCode',
    @SortDirection       NVARCHAR(4)   = N'ASC',
    @PageNumber          INT           = 1,
    @PageSize            INT           = 10
AS
BEGIN
    SET NOCOUNT ON;
    IF @PageNumber IS NULL OR @PageNumber < 1 SET @PageNumber = 1;
    IF @PageSize IS NULL OR @PageSize < 1 SET @PageSize = 10;
    IF @PageSize > 200 SET @PageSize = 200;
    SET @Search = NULLIF(LTRIM(RTRIM(@Search)), N'');
    IF @SortColumn IS NULL OR @SortColumn NOT IN (N'ChargeCode', N'ChargeName', N'AllocationMethod', N'IsActive', N'CreatedAtUtc') SET @SortColumn = N'ChargeCode';
    IF @SortDirection IS NULL OR UPPER(@SortDirection) NOT IN (N'ASC', N'DESC') SET @SortDirection = N'ASC';
    SET @SortDirection = UPPER(@SortDirection);

    SELECT c.Id, c.ChargeCode, c.ChargeName, c.AllocationMethod, c.IncludeInLandedCost, c.IsRecoverableTax, c.Description, c.IsActive,
           c.IsDeduction,                                                  -- (102)
           c.IsBivac,                                                      -- (124)
           UsageCount = (SELECT COUNT(*) FROM purchase.PurchaseCharges pc WHERE pc.ChargeTypeId = c.Id)
                      + (SELECT COUNT(*) FROM logistics.ContainerCharges cc WHERE cc.ChargeTypeId = c.Id),
           c.CreatedAtUtc, c.UpdatedAtUtc, c.RowVersion,
           COUNT(*) OVER () AS TotalCount
    FROM purchase.ChargeTypes c
    WHERE (@Search IS NULL OR c.ChargeCode LIKE N'%' + @Search + N'%' OR c.ChargeName LIKE N'%' + @Search + N'%')
      AND (@AllocationMethod IS NULL OR c.AllocationMethod = @AllocationMethod)
      AND (@IncludeInLandedCost IS NULL OR c.IncludeInLandedCost = @IncludeInLandedCost)
      AND (@IsActive IS NULL OR c.IsActive = @IsActive)
    ORDER BY
        CASE WHEN @SortDirection = N'ASC'  THEN CASE @SortColumn WHEN N'ChargeCode' THEN c.ChargeCode WHEN N'ChargeName' THEN c.ChargeName WHEN N'AllocationMethod' THEN c.AllocationMethod END END ASC,
        CASE WHEN @SortDirection = N'DESC' THEN CASE @SortColumn WHEN N'ChargeCode' THEN c.ChargeCode WHEN N'ChargeName' THEN c.ChargeName WHEN N'AllocationMethod' THEN c.AllocationMethod END END DESC,
        CASE WHEN @SortDirection = N'ASC'  AND @SortColumn = N'IsActive' THEN CAST(c.IsActive AS INT) END ASC,
        CASE WHEN @SortDirection = N'DESC' AND @SortColumn = N'IsActive' THEN CAST(c.IsActive AS INT) END DESC,
        CASE WHEN @SortDirection = N'ASC'  AND @SortColumn = N'CreatedAtUtc' THEN c.CreatedAtUtc END ASC,
        CASE WHEN @SortDirection = N'DESC' AND @SortColumn = N'CreatedAtUtc' THEN c.CreatedAtUtc END DESC,
        c.ChargeCode
    OFFSET (@PageNumber - 1) * @PageSize ROWS FETCH NEXT @PageSize ROWS ONLY;
END
GO

-- Re-created (124) from the body of script 102: + IsBivac.

CREATE OR ALTER PROCEDURE purchase.usp_ChargeType_Lookup
    @ActiveOnly BIT = 1, @IncludeId INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SELECT Id, ChargeCode, ChargeName, AllocationMethod, IncludeInLandedCost, IsRecoverableTax, IsActive,
           IsDeduction,                                                    -- (102)
           IsBivac                                                         -- (124)
    FROM purchase.ChargeTypes
    WHERE @ActiveOnly = 0 OR IsActive = 1 OR Id = @IncludeId
    ORDER BY ChargeName;
END
GO

/* ================================================================== 8. A BIVAC charge: its type by the tick, its cost first in first out, its warehouse */

-- Re-created (124) from the body of script 97: the BIVAC charge type is the one TICKED "BIVAC charge" (it was the code BIV),
-- and no cost per port is asked for: the cost is that of the oldest piece of the warehouse it is taken from.
-- @ContainerIds stays in the signature, unread.
CREATE OR ALTER FUNCTION logistics.fn_ContainerCharge_BivacBlock
(
    @ChargeTypeId INT,
    @BivacItemId  INT,
    @ContainerIds logistics.tvp_IdList READONLY
)
RETURNS TABLE
AS
RETURN
SELECT Reason = CAST(CASE
    WHEN t.IsBivac = 1 AND @BivacItemId IS NULL
        THEN N'A BIVAC charge names its BIVAC: choose which BIVAC item (Item Definition''s items with BIVAC Item ticked).'
    WHEN ISNULL(t.IsBivac, 0) = 0 AND @BivacItemId IS NOT NULL
        THEN N'Only a charge type ticked BIVAC charge names a BIVAC item (Configuration > Charge Types).'
    WHEN @BivacItemId IS NOT NULL AND (i.Id IS NULL OR i.IsBivac = 0 OR i.IsActive = 0)
        THEN N'The BIVAC item is not an active item with BIVAC Item ticked.'
    END AS NVARCHAR(400))
FROM (SELECT Dummy = 1) d
LEFT JOIN purchase.ChargeTypes t ON t.Id = @ChargeTypeId
LEFT JOIN inventory.Items i      ON i.Id = @BivacItemId;
GO

-- The warehouse a container's BIVAC piece is taken from: the one named on the charge (@WarehouseId), else the container's
-- own; NULL when that one is not an active warehouse at the bottom of the tree (an On the way warehouse is not one).
CREATE OR ALTER FUNCTION logistics.fn_Container_BivacWarehouse (@ContainerId INT, @WarehouseId INT)
RETURNS TABLE
AS
RETURN
SELECT c.Id AS ContainerId, c.ContainerRef, WarehouseId = w.Id, w.WarehouseCode, w.WarehouseName
FROM logistics.Containers c
LEFT JOIN masterdata.Warehouses w ON w.Id = ISNULL(@WarehouseId, c.WarehouseId) AND w.IsActive = 1 AND masterdata.fn_Warehouse_IsLeaf(w.Id) = 1
WHERE c.Id = @ContainerId;
GO

-- WHAT ADD CHARGE OFFERS FOR A BIVAC CHARGE (re-created (124) from script 97: no port, no cost per port).
--   1) the active BIVAC items with what the company holds of each;
--   2) with @ItemId: one row per container - the warehouse its piece is taken from (its own, or the one sent), and what
--      that piece costs first in first out. Containers that share a warehouse take one piece after the other, in the
--      order their charges are posted (the container's id): the first the oldest piece, the second the next...
--      HasPiece = 0: no piece is left for it there (CostBase is then the newest known cost, a proposal only).
CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_BivacOptions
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

-- THE BIVAC OUT OF A BIVAC CHARGE (re-created (124) from script 97). Called by usp_ContainerCharge_Post, in its
-- transaction, BEFORE the charge is divided over the container's items: 1 piece of the charge's BIVAC item leaves the
-- charge's warehouse (the one named on it, else the container's), first in first out, with the BIVAC Out's own procedures.
-- The charge keeps what the piece really cost (BivacFifoCostBase); an amount nobody typed BECOMES that cost, a typed one
-- stays and is the BIVAC Out's typed cost too.
CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_PostBivacOut
    @ChargeId INT,
    @UserId   INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @ItemId INT, @Date DATE, @BranchId INT, @WarehouseId INT, @Ref NVARCHAR(30), @ChargeRef NVARCHAR(100), @Msg NVARCHAR(400),
            @Typed BIT, @Amount DECIMAL(18,2);
    SELECT @ItemId = ch.BivacItemId, @Date = ch.ChargeDate, @BranchId = c.BranchId, @Ref = c.ContainerRef, @ChargeRef = ch.Reference,
           @Typed = ch.BivacCostTyped, @Amount = ch.AmountBase,
           @WarehouseId = (SELECT bw.WarehouseId FROM logistics.fn_Container_BivacWarehouse(ch.ContainerId, ch.BivacWarehouseId) bw)
    FROM logistics.ContainerCharges ch INNER JOIN logistics.Containers c ON c.Id = ch.ContainerId
    WHERE ch.Id = @ChargeId;
    IF @ItemId IS NULL RETURN;
    IF @WarehouseId IS NULL
    BEGIN
        SET @Msg = N'Container ' + @Ref + N' has no warehouse to take its BIVAC from (active, at the bottom of the tree): choose the warehouse on the charge, or set the container''s warehouse.';
        THROW 70010, @Msg, 1;
    END
    IF @Date > CAST(SYSUTCDATETIME() AS DATE) SET @Date = CAST(SYSUTCDATETIME() AS DATE);

    DECLARE @Lines inventory.tvp_StockDocumentLine, @DocId INT;
    INSERT INTO @Lines (LineNumber, ItemId, ItemUnitId, WarehouseId, ExpiryDate, Quantity, UnitCost, Notes)
    SELECT 1, @ItemId, u.Id, @WarehouseId, NULL, 1, CASE WHEN @Typed = 1 THEN @Amount END, LEFT(N'BIVAC of container ' + @Ref, 300)
    FROM (SELECT TOP (1) Id FROM inventory.ItemUnits WHERE ItemId = @ItemId ORDER BY CASE WHEN IsBaseUnit = 1 THEN 0 ELSE 1 END, Id) u;
    IF NOT EXISTS (SELECT 1 FROM @Lines)
    BEGIN
        SET @Msg = N'The BIVAC item has no unit: add its base unit on Item Definition first.';
        THROW 70010, @Msg, 1;
    END
    DECLARE @Notes NVARCHAR(1000) = N'Made by the BIVAC charge of container ' + @Ref + ISNULL(N' (' + @ChargeRef + N')', N'') + N'.';
    EXEC inventory.usp_StockDocument_Save @DocumentTypeCode = N'BIV_OUT', @DocumentDate = @Date, @BranchId = @BranchId,
         @WarehouseId = @WarehouseId, @ReferenceNo = @Ref, @Notes = @Notes, @Lines = @Lines, @UserId = @UserId, @NewId = @DocId OUTPUT;
    EXEC inventory.usp_StockDocument_Post @Id = @DocId, @UserId = @UserId;

    DECLARE @Fifo DECIMAL(18,4) = (SELECT SUM(l.FifoUnitCost * l.Quantity) FROM inventory.StockDocumentLines l WHERE l.DocumentId = @DocId);
    UPDATE logistics.ContainerCharges
    SET BivacOutDocumentId = @DocId, BivacWarehouseId = @WarehouseId, BivacFifoCostBase = @Fifo,
        Amount     = CASE WHEN BivacCostTyped = 0 AND @Fifo IS NOT NULL THEN ROUND(@Fifo, 2) ELSE Amount END,
        AmountBase = CASE WHEN BivacCostTyped = 0 AND @Fifo IS NOT NULL THEN ROUND(@Fifo, 2) ELSE AmountBase END
    WHERE Id = @ChargeId;
END
GO

-- Re-created (124) from the body of script 113: + @Bivac (last); a BIVAC charge's amount per container is the first in
-- first out cost of its piece (or the cost typed), not a port's; its warehouse and whether its cost was typed are kept.

CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_Create
    @ContainerIds     logistics.tvp_IdList READONLY,
    @MovementId       INT            = NULL,
    @ChargeTypeId     INT,
    @Description      NVARCHAR(200)  = NULL,
    @ProviderPartyId  INT            = NULL,
    @Reference        NVARCHAR(100)  = NULL,
    @ChargeDate       DATE,
    @CurrencyId       INT            = NULL,      -- NULL = base currency
    @RateType         TINYINT        = NULL,      -- NULL = 1 (official)
    @ExchangeRate     DECIMAL(18,6)  = NULL,      -- NULL = the rate of the charge date
    @TotalAmount      DECIMAL(18,2),
    @SplitRule        NVARCHAR(10)   = N'Pieces',
    @AllocationMethod NVARCHAR(10)   = NULL,      -- NULL = the charge type's method
    @Notes            NVARCHAR(300)  = NULL,
    @UserId           INT            = NULL,
    @BivacItemId      INT            = NULL,      -- (97) the BIVAC item of a BIVAC charge (charge type BIV)
    @PaymentType      TINYINT        = NULL,      -- (113) 1 Cash, 2 On account (NULL = On account)
    @PaymentMethodId  INT            = NULL,      -- (113) Cash: how it was paid
    @PaymentAccountId INT            = NULL,      -- (113) Cash: the cash / bank account it was paid from
    @PaymentReference NVARCHAR(100)  = NULL,      -- (113) Cash: a transfer no.
    @Bivac            logistics.tvp_ContainerBivac READONLY   -- (124) a BIVAC charge: per container, the warehouse its piece
                                                              --       is taken from and the cost typed (both optional)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Description = NULLIF(LTRIM(RTRIM(@Description)), N'');
    SET @Reference = NULLIF(LTRIM(RTRIM(@Reference)), N'');
    SET @Notes = NULLIF(LTRIM(RTRIM(@Notes)), N'');
    SET @SplitRule = ISNULL(NULLIF(LTRIM(RTRIM(@SplitRule)), N''), N'Pieces');
    SET @AllocationMethod = NULLIF(LTRIM(RTRIM(@AllocationMethod)), N'');
    SET @RateType = ISNULL(@RateType, 1);

    IF @ChargeDate IS NULL THROW 70000, 'The charge date is required.', 1;
    IF @TotalAmount IS NULL THROW 70000, 'The amount is required.', 1;
    IF @SplitRule NOT IN (N'Same', N'Equal', N'Pieces', N'Value') THROW 70000, 'Split rule must be Same, Equal, Pieces or Value.', 1;
    IF @AllocationMethod IS NOT NULL AND @AllocationMethod NOT IN (N'Value', N'Quantity', N'Weight', N'Volume', N'Manual')
        THROW 70000, 'Allocation method must be Value, Quantity, Weight, Volume or Manual.', 1;
    IF @RateType NOT IN (1, 2, 3) THROW 70000, 'Unknown rate type.', 1;
    IF @ExchangeRate IS NOT NULL AND @ExchangeRate <= 0 THROW 70000, 'The exchange rate must be greater than zero.', 1;

    DECLARE @Method NVARCHAR(10), @InLanded BIT, @TypeLabel NVARCHAR(120);
    SELECT @Method = ISNULL(@AllocationMethod, AllocationMethod), @InLanded = IncludeInLandedCost, @TypeLabel = ChargeCode + N' ' + ChargeName
    FROM purchase.ChargeTypes WHERE Id = @ChargeTypeId AND IsActive = 1;
    IF @Method IS NULL THROW 70000, 'Charge type not found or inactive.', 1;
    -- (102) A DEDUCTION TYPE LOWERS THE COST: what is typed is taken off (stored negative, whichever sign was sent). Any
    -- other type is a cost and cannot be negative.
    DECLARE @IsDeduction BIT = CASE WHEN EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @ChargeTypeId AND IsDeduction = 1) THEN 1 ELSE 0 END;
    IF @IsDeduction = 1
    BEGIN
        IF @TotalAmount = 0 THROW 70000, 'Enter the amount deducted.', 1;
        SET @TotalAmount = -ABS(@TotalAmount);
    END
    ELSE IF @TotalAmount < 0
        THROW 70000, 'The amount cannot be negative. To lower the cost, choose a deduction charge type (Deduction / refund).', 1;
    IF @ProviderPartyId IS NOT NULL AND NOT EXISTS (SELECT 1 FROM masterdata.Parties WHERE Id = @ProviderPartyId AND IsActive = 1)
        THROW 70000, 'The provider is not found or inactive.', 1;

    DECLARE @Ids TABLE (Id INT PRIMARY KEY);
    INSERT INTO @Ids (Id) SELECT Id FROM @ContainerIds;
    IF NOT EXISTS (SELECT 1 FROM @Ids) THROW 70000, 'Select at least one container.', 1;

    DECLARE @Msg NVARCHAR(400);

    -- (97, 124) A BIVAC CHARGE NAMES ITS BIVAC ITEM. Each container's charge is the cost of the piece taken for it, first
    -- in first out, from its warehouse (the container's, or the one named in @Bivac), in the base currency: the amount, the
    -- currency and the split typed are not used - unless a cost is typed for the container (@Bivac.CostBase), which stays.
    -- Its posting takes the piece out with a BIVAC Out (usp_ContainerCharge_Post) and gives an amount nobody typed the
    -- cost of that very piece.
    SET @Msg = (SELECT b.Reason FROM logistics.fn_ContainerCharge_BivacBlock(@ChargeTypeId, @BivacItemId, @ContainerIds) b);
    IF @Msg IS NOT NULL THROW 70000, @Msg, 1;
    IF @BivacItemId IS NOT NULL
    BEGIN
        IF EXISTS (SELECT 1 FROM @Bivac WHERE CostBase < 0) THROW 70000, 'The BIVAC cost cannot be negative.', 1;
        SELECT TOP (1) @Msg = N'Container ' + c.ContainerRef + N': ' + w.WarehouseCode + N' cannot give its BIVAC piece. Choose an active warehouse at the bottom of the tree.'
        FROM @Bivac b
        INNER JOIN logistics.Containers c  ON c.Id = b.ContainerId
        INNER JOIN masterdata.Warehouses w ON w.Id = b.WarehouseId
        WHERE b.ContainerId IN (SELECT Id FROM @Ids) AND (w.IsActive = 0 OR masterdata.fn_Warehouse_IsLeaf(w.Id) = 0)
        ORDER BY c.ContainerRef;
        IF @Msg IS NOT NULL THROW 70000, @Msg, 1;
        IF EXISTS (SELECT 1 FROM @Bivac b WHERE b.WarehouseId IS NOT NULL AND NOT EXISTS (SELECT 1 FROM masterdata.Warehouses w WHERE w.Id = b.WarehouseId))
            THROW 70000, 'A warehouse chosen for a BIVAC piece was not found.', 1;
    END
    SELECT TOP (1) @Msg = CASE WHEN c.Id IS NULL THEN N'A selected container no longer exists.'
                               ELSE N'Container ' + c.ContainerRef + N' is closed or cancelled.' END
    FROM @Ids x LEFT JOIN logistics.Containers c ON c.Id = x.Id
    WHERE c.Id IS NULL OR c.Status IN (7, 8)
    ORDER BY c.ContainerRef;
    IF @Msg IS NOT NULL THROW 70010, @Msg, 1;

    IF @MovementId IS NOT NULL
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM logistics.Movements WHERE Id = @MovementId AND Status <> 4)
            THROW 70000, 'The movement is not found or cancelled.', 1;
        SELECT TOP (1) @Msg = N'Container ' + c.ContainerRef + N' is not part of this movement.'
        FROM @Ids x INNER JOIN logistics.Containers c ON c.Id = x.Id
        WHERE NOT EXISTS (SELECT 1 FROM logistics.MovementContainers mc WHERE mc.MovementId = @MovementId AND mc.ContainerId = x.Id)
        ORDER BY c.ContainerRef;
        IF @Msg IS NOT NULL THROW 70000, @Msg, 1;
    END

    DECLARE @BaseCurrency INT = (SELECT TOP (1) Id FROM masterdata.Currencies WHERE IsBaseCurrency = 1 AND IsActive = 1);
    SET @CurrencyId = ISNULL(@CurrencyId, @BaseCurrency);
    IF NOT EXISTS (SELECT 1 FROM masterdata.Currencies WHERE Id = @CurrencyId AND IsActive = 1)
        THROW 70000, 'Currency not found or inactive.', 1;
    DECLARE @Rate DECIMAL(18,6) = CASE WHEN @CurrencyId = @BaseCurrency THEN 1
                                       ELSE COALESCE(@ExchangeRate, masterdata.fn_GetRate(@CurrencyId, @RateType, @ChargeDate)) END;
    IF @Rate IS NULL OR @Rate <= 0 THROW 70000, 'No exchange rate for this currency on the charge date. Add one or enter the rate.', 1;
    DECLARE @CurrencyCode NVARCHAR(10) = (SELECT CurrencyCode FROM masterdata.Currencies WHERE Id = @CurrencyId);

    -- split of the total over the containers
    DECLARE @Split TABLE (ContainerId INT PRIMARY KEY, Weight DECIMAL(38,10), Share DECIMAL(38,10), Amount DECIMAL(18,2));
    INSERT INTO @Split (ContainerId, Weight)
    SELECT x.Id, CASE @SplitRule WHEN N'Pieces' THEN ISNULL(q.Qty, 0) WHEN N'Value' THEN ISNULL(q.Val, 0) ELSE 1 END
    FROM @Ids x
    OUTER APPLY (SELECT Qty = SUM(CAST(ISNULL(cl.ReceivedQuantityBase, cl.QuantityBase) AS DECIMAL(38,10))),
                        Val = SUM(CAST(ISNULL(cl.ReceivedQuantityBase, cl.QuantityBase) AS DECIMAL(38,10))
                                  * COALESCE(cl.FobCostBase, inv.UnitValue, po.UnitValue, 0))
                 FROM logistics.ContainerLines cl
                 OUTER APPLY (SELECT UnitValue = SUM(pil.LineTotal / pid.ExchangeRate) / NULLIF(SUM(pil.QuantityBase), 0)
                              FROM purchase.PurchaseDocumentLines pil
                              INNER JOIN purchase.PurchaseDocuments pid ON pid.Id = pil.DocumentId
                              WHERE pil.ContainerLineId = cl.Id AND pid.Status IN (1, 2, 4)) inv
                 OUTER APPLY (SELECT UnitValue = pol.LineTotal / pod.ExchangeRate / NULLIF(pol.QuantityBase, 0)
                              FROM purchase.PurchaseDocumentLines pol
                              INNER JOIN purchase.PurchaseDocuments pod ON pod.Id = pol.DocumentId
                              WHERE pol.Id = cl.PoLineId) po
                 WHERE cl.ContainerId = x.Id) q;

    DECLARE @Count INT = (SELECT COUNT(*) FROM @Split), @W DECIMAL(38,10) = (SELECT SUM(Weight) FROM @Split);
    IF @Count > 1 AND @SplitRule IN (N'Pieces', N'Value') AND (@W IS NULL OR @W <= 0)
        THROW 70013, 'The selected containers have no items (or no value) to split the amount by. Use Equal or Same.', 1;

    IF @Count = 1 OR @SplitRule = N'Same'
        UPDATE @Split SET Amount = @TotalAmount;
    ELSE
    BEGIN
        UPDATE @Split SET Share = CAST(@TotalAmount AS DECIMAL(38,10)) * Weight / @W;
        UPDATE @Split SET Amount = FLOOR(Share * 100) / 100;
        DECLARE @Cents INT = CAST(ROUND((@TotalAmount - (SELECT SUM(Amount) FROM @Split)) * 100, 0) AS INT);
        IF @Cents > 0
        BEGIN
            WITH r AS (SELECT ContainerId, Rn = ROW_NUMBER() OVER (ORDER BY Share * 100 - FLOOR(Share * 100) DESC, Weight DESC, ContainerId) FROM @Split)
            UPDATE s SET Amount = s.Amount + 0.01
            FROM @Split s INNER JOIN r ON r.ContainerId = s.ContainerId
            WHERE r.Rn <= @Cents;
        END
    END

    -- (124) a BIVAC charge: each container's amount is the cost of its piece, first in first out (the containers of one
    --       warehouse one piece after the other, by container id: the order their charges are posted in), or the cost
    --       typed for it; in the base currency
    DECLARE @BivacRows TABLE (ContainerId INT PRIMARY KEY, WarehouseId INT NULL, Typed BIT NOT NULL, Amount DECIMAL(18,2) NOT NULL);
    IF @BivacItemId IS NOT NULL
    BEGIN
        SET @CurrencyId = @BaseCurrency;
        SET @Rate = 1;
        SET @CurrencyCode = (SELECT CurrencyCode FROM masterdata.Currencies WHERE Id = @BaseCurrency);
        INSERT INTO @BivacRows (ContainerId, WarehouseId, Typed, Amount)
        SELECT r.ContainerId, r.WarehouseId, CASE WHEN r.CostBase IS NOT NULL THEN 1 ELSE 0 END,
               ISNULL(r.CostBase, ROUND(ISNULL(f.UnitCostBase, 0), 2))
        FROM (SELECT s.ContainerId, bw.WarehouseId, b.CostBase,
                     Skipped = ROW_NUMBER() OVER (PARTITION BY bw.WarehouseId ORDER BY s.ContainerId) - 1
              FROM @Split s
              LEFT JOIN @Bivac b ON b.ContainerId = s.ContainerId
              CROSS APPLY logistics.fn_Container_BivacWarehouse(s.ContainerId, b.WarehouseId) bw) r
        OUTER APPLY (SELECT c.UnitCostBase FROM inventory.fn_Fifo_Cost(@BivacItemId, r.WarehouseId, r.Skipped, 1) c WHERE r.WarehouseId IS NOT NULL) f;
        UPDATE s SET Amount = b.Amount FROM @Split s INNER JOIN @BivacRows b ON b.ContainerId = s.ContainerId;
        SET @TotalAmount = (SELECT SUM(Amount) FROM @Split);
        SET @SplitRule = N'Same';
    END

    -- (113) how the charge is paid: Cash pays it when it is posted, On account leaves it payable to its provider
    SET @PaymentType = ISNULL(@PaymentType, 2);
    SET @PaymentReference = NULLIF(LTRIM(RTRIM(@PaymentReference)), N'');
    IF @PaymentType = 2 SELECT @PaymentMethodId = NULL, @PaymentAccountId = NULL, @PaymentReference = NULL;
    SET @Msg = (SELECT p.Message FROM logistics.fn_ContainerCharge_PaymentProblem(@PaymentType, @PaymentMethodId, @PaymentAccountId,
                                                                                  @CurrencyId, @ProviderPartyId, @ChargeTypeId) p);
    IF @Msg IS NOT NULL THROW 70000, @Msg, 1;

    DECLARE @Group UNIQUEIDENTIFIER = CASE WHEN @Count > 1 THEN NEWID() END;
    DECLARE @New TABLE (Id INT PRIMARY KEY, ContainerId INT);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- (96) A PROVIDER'S INVOICE IS ENTERED ONCE: the reference of a provider (or of no provider) is refused when a charge
        -- not cancelled already carries it - one charge for all its containers (this call, Apply to other containers..., or
        -- the import, which keep one group). Under one lock, so two users typing the same invoice cannot both pass.
        IF @Reference IS NOT NULL
        BEGIN
            EXEC sp_getapplock @Resource = N'logistics.ContainerChargeReference', @LockMode = N'Exclusive',
                 @LockOwner = N'Transaction', @LockTimeout = 30000;
            SET @Msg = (SELECT r.Message FROM logistics.fn_ContainerCharge_ReferenceClash(@ProviderPartyId, @Reference, NULL, NULL) r);
            IF @Msg IS NOT NULL THROW 70001, @Msg, 1;
        END

        INSERT INTO logistics.ContainerCharges (ContainerId, MovementId, GroupId, ChargeTypeId, Description, ProviderPartyId, Reference, ChargeDate,
                                                CurrencyId, RateType, ExchangeRate, Amount, AmountBase, AllocationMethod, IncludeInLandedCost, Notes, CreatedBy,
                                                BivacItemId, PaymentType, PaymentMethodId, PaymentAccountId, PaymentReference,
                                                BivacWarehouseId, BivacCostTyped)
        OUTPUT inserted.Id, inserted.ContainerId INTO @New (Id, ContainerId)
        SELECT s.ContainerId, @MovementId, @Group, @ChargeTypeId, @Description, @ProviderPartyId, @Reference, @ChargeDate,
               @CurrencyId, @RateType, @Rate, s.Amount, ROUND(s.Amount / @Rate, 2), @Method, @InLanded, @Notes, @UserId,
               @BivacItemId, @PaymentType, @PaymentMethodId, @PaymentAccountId, @PaymentReference,
               b.WarehouseId, ISNULL(b.Typed, 0)
        FROM @Split s
        LEFT JOIN @BivacRows b ON b.ContainerId = s.ContainerId;

        DECLARE @ChargeId INT;
        DECLARE newc CURSOR LOCAL FAST_FORWARD FOR SELECT Id FROM @New ORDER BY Id;
        OPEN newc;
        FETCH NEXT FROM newc INTO @ChargeId;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC logistics.usp_ContainerCharge_Allocate @ChargeId, 1;
            FETCH NEXT FROM newc INTO @ChargeId;
        END
        CLOSE newc;
        DEALLOCATE newc;

        INSERT INTO logistics.ContainerAudit (ContainerId, Action, Details, UserId)
        SELECT n.ContainerId, N'Updated',
               LEFT(N'Charge added (draft): ' + @TypeLabel + N' ' + CAST(ch.Amount AS NVARCHAR(30)) + N' ' + @CurrencyCode
                    + CASE WHEN @Count > 1 THEN N' (' + @SplitRule + N' split of ' + CAST(@TotalAmount AS NVARCHAR(30)) + N' over '
                                                + CAST(@Count AS NVARCHAR(10)) + N' containers)' ELSE N'' END, 500),
               @UserId
        FROM @New n INNER JOIN logistics.ContainerCharges ch ON ch.Id = n.Id;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    SELECT ch.Id, ch.ContainerId, c.ContainerRef, c.ContainerNo, ch.GroupId, ch.Amount, ch.AmountBase, ch.Status, ch.RowVersion
    FROM @New n
    INNER JOIN logistics.ContainerCharges ch ON ch.Id = n.Id
    INNER JOIN logistics.Containers c        ON c.Id = ch.ContainerId
    ORDER BY c.ContainerRef;
END
GO

-- Re-created (124) from the body of script 113: the BIVAC type by its tick; + @BivacWarehouseId, @BivacCostTyped (last): a
-- BIVAC draft's warehouse and whether its amount is typed or first in first out. Nothing else changes.

CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_Update
    @Id               INT,
    @MovementId       INT            = NULL,
    @ChargeTypeId     INT,
    @Description      NVARCHAR(200)  = NULL,
    @ProviderPartyId  INT            = NULL,
    @Reference        NVARCHAR(100)  = NULL,
    @ChargeDate       DATE,
    @CurrencyId       INT            = NULL,
    @RateType         TINYINT        = NULL,
    @ExchangeRate     DECIMAL(18,6)  = NULL,
    @Amount           DECIMAL(18,2),
    @AllocationMethod NVARCHAR(10)   = NULL,
    @Notes            NVARCHAR(300)  = NULL,
    @Manual           logistics.tvp_ChargeManual READONLY,
    @RowVersion       BINARY(8)      = NULL,
    @UserId           INT            = NULL,
    @PaymentType      TINYINT        = NULL,      -- (113) 1 Cash, 2 On account (NULL = On account)
    @PaymentMethodId  INT            = NULL,
    @PaymentAccountId INT            = NULL,
    @PaymentReference NVARCHAR(100)  = NULL,
    @BivacWarehouseId INT            = NULL,      -- (124) a BIVAC charge: where its piece is taken from (NULL = as it is)
    @BivacCostTyped   BIT            = NULL       -- (124) 1 = @Amount is typed, 0 = first in first out (NULL = as it is, typed when @Amount changes)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Description = NULLIF(LTRIM(RTRIM(@Description)), N'');
    SET @Reference = NULLIF(LTRIM(RTRIM(@Reference)), N'');
    SET @Notes = NULLIF(LTRIM(RTRIM(@Notes)), N'');
    SET @AllocationMethod = NULLIF(LTRIM(RTRIM(@AllocationMethod)), N'');
    SET @RateType = ISNULL(@RateType, 1);

    DECLARE @ContainerId INT, @Status TINYINT, @CtStatus TINYINT;
    SELECT @ContainerId = ch.ContainerId, @Status = ch.Status, @CtStatus = c.Status
    FROM logistics.ContainerCharges ch INNER JOIN logistics.Containers c ON c.Id = ch.ContainerId
    WHERE ch.Id = @Id;
    IF @ContainerId IS NULL THROW 70006, 'Charge not found.', 1;
    IF @Status <> 1 THROW 70005, 'Only a draft charge can be changed. Cancel a posted charge and enter it again.', 1;
    IF @CtStatus IN (7, 8) THROW 70010, 'The container is closed or cancelled.', 1;
    IF @RowVersion IS NOT NULL AND NOT EXISTS (SELECT 1 FROM logistics.ContainerCharges WHERE Id = @Id AND RowVersion = @RowVersion)
        THROW 70004, 'This charge was modified by another user. Reload the page and try again.', 1;

    IF @ChargeDate IS NULL THROW 70000, 'The charge date is required.', 1;
    IF @Amount IS NULL THROW 70000, 'The amount is required.', 1;
    IF @AllocationMethod IS NOT NULL AND @AllocationMethod NOT IN (N'Value', N'Quantity', N'Weight', N'Volume', N'Manual')
        THROW 70000, 'Allocation method must be Value, Quantity, Weight, Volume or Manual.', 1;
    IF @RateType NOT IN (1, 2, 3) THROW 70000, 'Unknown rate type.', 1;
    IF @ExchangeRate IS NOT NULL AND @ExchangeRate <= 0 THROW 70000, 'The exchange rate must be greater than zero.', 1;

    DECLARE @Method NVARCHAR(10), @InLanded BIT;
    SELECT @Method = ISNULL(@AllocationMethod, AllocationMethod), @InLanded = IncludeInLandedCost
    FROM purchase.ChargeTypes WHERE Id = @ChargeTypeId AND IsActive = 1;
    IF @Method IS NULL THROW 70000, 'Charge type not found or inactive.', 1;
    -- (102) A DEDUCTION TYPE LOWERS THE COST: what is typed is taken off (stored negative, whichever sign was sent). Any
    -- other type is a cost and cannot be negative.
    DECLARE @IsDeduction BIT = CASE WHEN EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @ChargeTypeId AND IsDeduction = 1) THEN 1 ELSE 0 END;
    IF @IsDeduction = 1
    BEGIN
        IF @Amount = 0 THROW 70000, 'Enter the amount deducted.', 1;
        SET @Amount = -ABS(@Amount);
    END
    ELSE IF @Amount < 0
        THROW 70000, 'The amount cannot be negative. To lower the cost, choose a deduction charge type (Deduction / refund).', 1;
    -- (102) the manual shares of a deduction are shares of what is taken off: negative, whichever sign was sent
    DECLARE @M TABLE (ContainerLineId INT NOT NULL, AmountBase DECIMAL(18,2) NOT NULL);
    INSERT INTO @M (ContainerLineId, AmountBase)
    SELECT ContainerLineId, CASE WHEN @IsDeduction = 1 THEN -ABS(AmountBase) ELSE AmountBase END FROM @Manual;
    IF @ProviderPartyId IS NOT NULL AND NOT EXISTS (SELECT 1 FROM masterdata.Parties WHERE Id = @ProviderPartyId AND IsActive = 1)
        THROW 70000, 'The provider is not found or inactive.', 1;
    -- (97) a BIVAC charge keeps its type (its BIVAC item goes with it); another charge does not become one here
    DECLARE @WasBivac BIT = CASE WHEN EXISTS (SELECT 1 FROM logistics.ContainerCharges WHERE Id = @Id AND BivacItemId IS NOT NULL) THEN 1 ELSE 0 END;
    DECLARE @IsBivacType BIT = CASE WHEN EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @ChargeTypeId AND IsBivac = 1) THEN 1 ELSE 0 END;   -- (124) the tick, not the code
    IF @WasBivac = 1 AND @IsBivacType = 0
        THROW 70000, 'A BIVAC charge keeps its charge type: delete this draft and add the charge again with Add charge.', 1;
    IF @WasBivac = 0 AND @IsBivacType = 1
        THROW 70000, 'A BIVAC charge is added with Add charge, where its BIVAC item is chosen: delete this draft and add it there.', 1;
    IF @MovementId IS NOT NULL AND NOT EXISTS (SELECT 1 FROM logistics.MovementContainers mc INNER JOIN logistics.Movements m ON m.Id = mc.MovementId
                                               WHERE mc.MovementId = @MovementId AND mc.ContainerId = @ContainerId AND m.Status <> 4)
        THROW 70000, 'The container is not part of this movement (or the movement is cancelled).', 1;

    DECLARE @BaseCurrency INT = (SELECT TOP (1) Id FROM masterdata.Currencies WHERE IsBaseCurrency = 1 AND IsActive = 1);
    -- (124) A BIVAC CHARGE stays in the base currency; its warehouse may change (active, at the bottom of the tree), and its
    --       amount is typed or first in first out: the cost of the oldest piece of its warehouse now (the posting takes
    --       the real one). Sent without the flag by an older page: typed as soon as the amount differs from the stored one.
    IF @WasBivac = 1
    BEGIN
        SET @CurrencyId = @BaseCurrency;
        SET @ExchangeRate = NULL;
        DECLARE @BivItem INT, @OldTyped BIT, @OldAmount DECIMAL(18,2), @OldWarehouse INT;
        SELECT @BivItem = BivacItemId, @OldTyped = BivacCostTyped, @OldAmount = Amount, @OldWarehouse = BivacWarehouseId
        FROM logistics.ContainerCharges WHERE Id = @Id;
        SET @BivacWarehouseId = ISNULL(@BivacWarehouseId, @OldWarehouse);
        IF @BivacWarehouseId IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM masterdata.Warehouses w WHERE w.Id = @BivacWarehouseId AND w.IsActive = 1 AND masterdata.fn_Warehouse_IsLeaf(w.Id) = 1)
            THROW 70000, 'The warehouse cannot give the BIVAC piece. Choose an active warehouse at the bottom of the tree.', 1;
        SET @BivacCostTyped = ISNULL(@BivacCostTyped, CASE WHEN @Amount <> @OldAmount THEN 1 ELSE @OldTyped END);
        IF @BivacCostTyped = 0
            SET @Amount = ISNULL((SELECT ROUND(f.UnitCostBase, 2)
                                  FROM logistics.fn_Container_BivacWarehouse(@ContainerId, @BivacWarehouseId) bw
                                  CROSS APPLY inventory.fn_Fifo_Cost(@BivItem, bw.WarehouseId, 0, 1) f
                                  WHERE bw.WarehouseId IS NOT NULL), @Amount);
    END
    ELSE
        SELECT @BivacWarehouseId = NULL, @BivacCostTyped = 0;
    SET @CurrencyId = ISNULL(@CurrencyId, @BaseCurrency);
    IF NOT EXISTS (SELECT 1 FROM masterdata.Currencies WHERE Id = @CurrencyId AND IsActive = 1)
        THROW 70000, 'Currency not found or inactive.', 1;
    DECLARE @Rate DECIMAL(18,6) = CASE WHEN @CurrencyId = @BaseCurrency THEN 1
                                       ELSE COALESCE(@ExchangeRate, masterdata.fn_GetRate(@CurrencyId, @RateType, @ChargeDate)) END;
    IF @Rate IS NULL OR @Rate <= 0 THROW 70000, 'No exchange rate for this currency on the charge date. Add one or enter the rate.', 1;
    DECLARE @AmountBase DECIMAL(18,2) = ROUND(@Amount / @Rate, 2);

    IF @Method = N'Manual' AND @InLanded = 1 AND EXISTS (SELECT 1 FROM @M)
    BEGIN
        IF EXISTS (SELECT 1 FROM @M m WHERE NOT EXISTS (SELECT 1 FROM logistics.ContainerLines cl WHERE cl.Id = m.ContainerLineId AND cl.ContainerId = @ContainerId))
            THROW 70000, 'A manual share refers to a line that is not in the container.', 1;
        IF @IsDeduction = 0 AND EXISTS (SELECT 1 FROM @M WHERE AmountBase < 0) THROW 70000, 'Manual shares cannot be negative.', 1;
        IF ABS((SELECT SUM(AmountBase) FROM @M) - @AmountBase) > 0.01
        BEGIN
            DECLARE @Msg NVARCHAR(400) = N'The manual shares (' + CAST((SELECT SUM(AmountBase) FROM @M) AS NVARCHAR(30))
                                       + N') must add up to the charge in base currency (' + CAST(@AmountBase AS NVARCHAR(30)) + N').';
            THROW 70013, @Msg, 1;
        END
    END

    -- (113) how the charge is paid (see Create)
    SET @PaymentType = ISNULL(@PaymentType, 2);
    SET @PaymentReference = NULLIF(LTRIM(RTRIM(@PaymentReference)), N'');
    IF @PaymentType = 2 SELECT @PaymentMethodId = NULL, @PaymentAccountId = NULL, @PaymentReference = NULL;
    DECLARE @PayMsg NVARCHAR(400) = (SELECT p.Message FROM logistics.fn_ContainerCharge_PaymentProblem(@PaymentType, @PaymentMethodId,
                                         @PaymentAccountId, @CurrencyId, @ProviderPartyId, @ChargeTypeId) p);
    IF @PayMsg IS NOT NULL THROW 70000, @PayMsg, 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- (96) a provider's invoice is entered once: the charges of this charge's own group keep it
        IF @Reference IS NOT NULL
        BEGIN
            EXEC sp_getapplock @Resource = N'logistics.ContainerChargeReference', @LockMode = N'Exclusive',
                 @LockOwner = N'Transaction', @LockTimeout = 30000;
            DECLARE @Clash NVARCHAR(400) = (SELECT r.Message
                                            FROM logistics.fn_ContainerCharge_ReferenceClash(
                                                     @ProviderPartyId, @Reference,
                                                     (SELECT GroupId FROM logistics.ContainerCharges WHERE Id = @Id), @Id) r);
            IF @Clash IS NOT NULL THROW 70001, @Clash, 1;
        END

        UPDATE logistics.ContainerCharges
        SET MovementId = @MovementId, ChargeTypeId = @ChargeTypeId, Description = @Description, ProviderPartyId = @ProviderPartyId,
            Reference = @Reference, ChargeDate = @ChargeDate, CurrencyId = @CurrencyId, RateType = @RateType, ExchangeRate = @Rate,
            Amount = @Amount, AmountBase = @AmountBase, AllocationMethod = @Method, IncludeInLandedCost = @InLanded, Notes = @Notes,
            PaymentType = @PaymentType, PaymentMethodId = @PaymentMethodId, PaymentAccountId = @PaymentAccountId, PaymentReference = @PaymentReference,
            BivacWarehouseId = @BivacWarehouseId, BivacCostTyped = @BivacCostTyped,                                  -- (124)
            UpdatedAtUtc = SYSUTCDATETIME(), UpdatedBy = @UserId
        WHERE Id = @Id;

        IF @Method = N'Manual' AND @InLanded = 1
        BEGIN
            IF EXISTS (SELECT 1 FROM @M)
            BEGIN
                DELETE FROM logistics.ContainerChargeAllocations WHERE ChargeId = @Id;
                INSERT INTO logistics.ContainerChargeAllocations (ChargeId, ContainerLineId, Basis, AmountBase, IsManual)
                SELECT @Id, ContainerLineId, NULL, AmountBase, 1 FROM @M WHERE AmountBase <> 0;     -- (102) a deduction's shares are negative
            END
            ELSE
                DELETE FROM logistics.ContainerChargeAllocations WHERE ChargeId = @Id AND IsManual = 0;
        END
        ELSE
            EXEC logistics.usp_ContainerCharge_Allocate @Id, 1;

        INSERT INTO logistics.ContainerAudit (ContainerId, Action, Details, UserId)
        SELECT @ContainerId, N'Updated', LEFT(N'Charge changed (draft): ' + t.ChargeCode + N' ' + t.ChargeName + N' '
                                               + CAST(@Amount AS NVARCHAR(30)) + N' ' + cur.CurrencyCode, 500), @UserId
        FROM purchase.ChargeTypes t CROSS JOIN masterdata.Currencies cur
        WHERE t.Id = @ChargeTypeId AND cur.Id = @CurrencyId;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

-- Re-created (124) from the body of script 113: a copy of a BIVAC charge takes the next oldest piece of each container's own
-- warehouse (it took the cost of each container's port); a typed amount is copied as typed. Nothing else changes.

CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_CopyToContainers
    @ChargeId         INT,
    @ContainerIds     logistics.tvp_IdList READONLY,
    @Amount           DECIMAL(18,2) = NULL,
    @ChargeDate       DATE          = NULL,
    @AllocationMethod NVARCHAR(10)  = NULL,
    @Post             BIT           = 0,
    @UserId           INT           = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @AllocationMethod = NULLIF(LTRIM(RTRIM(@AllocationMethod)), N'');

    DECLARE @SrcContainer INT, @SrcRef NVARCHAR(30), @SrcStatus TINYINT, @GroupId UNIQUEIDENTIFIER, @SrcMovement INT,
            @TypeId INT, @SrcMethod NVARCHAR(10), @SrcAmount DECIMAL(18,2), @SrcDate DATE, @CurrencyId INT, @RateType TINYINT,
            @Rate DECIMAL(18,6), @InLanded BIT, @Description NVARCHAR(200), @ProviderId INT, @Reference NVARCHAR(100),
            @Notes NVARCHAR(300), @SrcBivac INT, @SrcTyped BIT;
    DECLARE @AmountSent BIT = CASE WHEN @Amount IS NOT NULL THEN 1 ELSE 0 END;   -- (124)
    SELECT @SrcBivac = ch.BivacItemId,   -- (97)
           @SrcTyped = ch.BivacCostTyped,   -- (124)
           @SrcContainer = ch.ContainerId, @SrcRef = c.ContainerRef, @SrcStatus = ch.Status, @GroupId = ch.GroupId,
           @SrcMovement = ch.MovementId, @TypeId = ch.ChargeTypeId, @SrcMethod = ch.AllocationMethod, @SrcAmount = ch.Amount,
           @SrcDate = ch.ChargeDate, @CurrencyId = ch.CurrencyId, @RateType = ch.RateType, @Rate = ch.ExchangeRate,
           @InLanded = ch.IncludeInLandedCost, @Description = ch.Description, @ProviderId = ch.ProviderPartyId,
           @Reference = ch.Reference, @Notes = ch.Notes
    FROM logistics.ContainerCharges ch
    INNER JOIN logistics.Containers c ON c.Id = ch.ContainerId
    WHERE ch.Id = @ChargeId;

    IF @SrcContainer IS NULL THROW 70006, 'Charge not found.', 1;
    IF @SrcStatus = 3 THROW 70010, 'A cancelled charge cannot be copied.', 1;
    -- (102) the sign is decided below, from the charge type: a deduction's copies are deductions
    IF @AllocationMethod IS NOT NULL AND @AllocationMethod NOT IN (N'Value', N'Quantity', N'Weight', N'Volume')
        THROW 70000, 'Allocation method of the copies must be Value, Quantity, Weight or Volume (a manual split can be typed on each draft afterwards).', 1;

    DECLARE @TypeMethod NVARCHAR(10), @TypeLabel NVARCHAR(120);
    SELECT @TypeMethod = AllocationMethod, @TypeLabel = ChargeCode + N' ' + ChargeName
    FROM purchase.ChargeTypes WHERE Id = @TypeId AND IsActive = 1;
    IF @TypeLabel IS NULL THROW 70000, 'The charge type of this charge is no longer active.', 1;

    DECLARE @Method NVARCHAR(10) = COALESCE(@AllocationMethod, CASE WHEN @SrcMethod = N'Manual' THEN @TypeMethod ELSE @SrcMethod END);
    IF @Method IS NULL OR @Method NOT IN (N'Value', N'Quantity', N'Weight', N'Volume') SET @Method = N'Value';
    SET @Amount = ISNULL(@Amount, @SrcAmount);
    IF EXISTS (SELECT 1 FROM purchase.ChargeTypes WHERE Id = @TypeId AND IsDeduction = 1)
        SET @Amount = -ABS(@Amount);
    ELSE IF @Amount < 0
        THROW 70000, 'The amount cannot be negative.', 1;
    SET @ChargeDate = ISNULL(@ChargeDate, @SrcDate);
    DECLARE @AmountBase DECIMAL(18,2) = ROUND(@Amount / @Rate, 2);
    DECLARE @CurrencyCode NVARCHAR(10) = (SELECT CurrencyCode FROM masterdata.Currencies WHERE Id = @CurrencyId);

    -- the original's container is skipped (it already has the charge)
    DECLARE @Ids TABLE (Id INT NOT NULL PRIMARY KEY);
    INSERT INTO @Ids (Id) SELECT Id FROM @ContainerIds WHERE Id <> @SrcContainer;
    IF NOT EXISTS (SELECT 1 FROM @Ids) THROW 70000, 'Select at least one other container.', 1;

    DECLARE @Msg NVARCHAR(400);
    SELECT TOP (1) @Msg = CASE WHEN c.Id IS NULL THEN N'A selected container no longer exists.'
                               ELSE N'Container ' + c.ContainerRef + N' is closed or cancelled.' END
    FROM @Ids x LEFT JOIN logistics.Containers c ON c.Id = x.Id
    WHERE c.Id IS NULL OR c.Status IN (7, 8)
    ORDER BY c.ContainerRef;
    IF @Msg IS NOT NULL THROW 70010, @Msg, 1;

    IF @GroupId IS NOT NULL
    BEGIN
        SELECT TOP (1) @Msg = N'Container ' + c.ContainerRef + N' already has this charge.'
        FROM @Ids x INNER JOIN logistics.Containers c ON c.Id = x.Id
        WHERE EXISTS (SELECT 1 FROM logistics.ContainerCharges g WHERE g.GroupId = @GroupId AND g.ContainerId = x.Id AND g.Status <> 3)
        ORDER BY c.ContainerRef;
        IF @Msg IS NOT NULL THROW 70001, @Msg, 1;
    END

    -- (97, 124) a copy of a BIVAC charge: the same BIVAC item, each container taking the next oldest piece of ITS OWN
    -- warehouse (first in first out; the containers of one warehouse by container id). A typed amount - the original's,
    -- or one sent with the copy - is copied as typed.
    DECLARE @CopyTyped BIT = CASE WHEN @SrcBivac IS NOT NULL AND (@SrcTyped = 1 OR @AmountSent = 1) THEN 1 ELSE 0 END;
    DECLARE @BivacRows TABLE (ContainerId INT PRIMARY KEY, WarehouseId INT NULL, Amount DECIMAL(18,2) NOT NULL);
    IF @SrcBivac IS NOT NULL
    BEGIN
        DECLARE @Targets logistics.tvp_IdList;
        INSERT INTO @Targets (Id) SELECT Id FROM @Ids;
        SET @Msg = (SELECT b.Reason FROM logistics.fn_ContainerCharge_BivacBlock(@TypeId, @SrcBivac, @Targets) b);
        IF @Msg IS NOT NULL THROW 70000, @Msg, 1;
        INSERT INTO @BivacRows (ContainerId, WarehouseId, Amount)
        SELECT r.ContainerId, r.WarehouseId, CASE WHEN @CopyTyped = 1 THEN @Amount ELSE ROUND(ISNULL(f.UnitCostBase, 0), 2) END
        FROM (SELECT ContainerId = x.Id, bw.WarehouseId,
                     Skipped = ROW_NUMBER() OVER (PARTITION BY bw.WarehouseId ORDER BY x.Id) - 1
              FROM @Ids x CROSS APPLY logistics.fn_Container_BivacWarehouse(x.Id, NULL) bw) r
        OUTER APPLY (SELECT c.UnitCostBase FROM inventory.fn_Fifo_Cost(@SrcBivac, r.WarehouseId, r.Skipped, 1) c WHERE r.WarehouseId IS NOT NULL) f;
    END

    DECLARE @New TABLE (Id INT NOT NULL PRIMARY KEY, ContainerId INT NOT NULL);
    DECLARE @NewChargeId INT, @Ref NVARCHAR(30) = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- read again under lock: two users copying the same charge at the same moment
        SELECT @GroupId = GroupId, @SrcStatus = Status
        FROM logistics.ContainerCharges WITH (UPDLOCK, HOLDLOCK)
        WHERE Id = @ChargeId;
        IF @@ROWCOUNT = 0 THROW 70006, 'Charge not found.', 1;
        IF @SrcStatus = 3 THROW 70010, 'A cancelled charge cannot be copied.', 1;
        IF @GroupId IS NOT NULL
        BEGIN
            SELECT TOP (1) @Msg = N'Container ' + c.ContainerRef + N' already has this charge.'
            FROM @Ids x INNER JOIN logistics.Containers c ON c.Id = x.Id
            WHERE EXISTS (SELECT 1 FROM logistics.ContainerCharges g WHERE g.GroupId = @GroupId AND g.ContainerId = x.Id AND g.Status <> 3)
            ORDER BY c.ContainerRef;
            IF @Msg IS NOT NULL THROW 70001, @Msg, 1;
        END
        ELSE
        BEGIN
            SET @GroupId = NEWID();
            UPDATE logistics.ContainerCharges SET GroupId = @GroupId WHERE Id = @ChargeId;
        END

        INSERT INTO logistics.ContainerCharges (ContainerId, MovementId, GroupId, ChargeTypeId, Description, ProviderPartyId, Reference, ChargeDate,
                                                CurrencyId, RateType, ExchangeRate, Amount, AmountBase, AllocationMethod, IncludeInLandedCost, Notes, CreatedBy,
                                                BivacItemId, BivacWarehouseId, BivacCostTyped)
        OUTPUT inserted.Id, inserted.ContainerId INTO @New (Id, ContainerId)
        SELECT x.Id,
               CASE WHEN @SrcMovement IS NOT NULL
                         AND EXISTS (SELECT 1 FROM logistics.MovementContainers mc
                                     INNER JOIN logistics.Movements m ON m.Id = mc.MovementId
                                     WHERE mc.MovementId = @SrcMovement AND mc.ContainerId = x.Id AND m.Status <> 4)
                    THEN @SrcMovement END,
               @GroupId, @TypeId, @Description, @ProviderId, @Reference, @ChargeDate,
               @CurrencyId, @RateType, @Rate,
               CASE WHEN @SrcBivac IS NOT NULL THEN bc.Amount ELSE @Amount END,
               CASE WHEN @SrcBivac IS NOT NULL THEN ROUND(bc.Amount / @Rate, 2) ELSE @AmountBase END,
               @Method, @InLanded, @Notes, @UserId, @SrcBivac, bc.WarehouseId, @CopyTyped
        FROM @Ids x
        LEFT JOIN @BivacRows bc ON bc.ContainerId = x.Id;

        -- (113) the copies are paid as the charge copied is
        UPDATE ch SET PaymentType = src.PaymentType, PaymentMethodId = src.PaymentMethodId, PaymentAccountId = src.PaymentAccountId,
                      PaymentReference = src.PaymentReference
        FROM logistics.ContainerCharges ch
        INNER JOIN @New n ON n.Id = ch.Id
        CROSS JOIN logistics.ContainerCharges src
        WHERE src.Id = @ChargeId;

        DECLARE new_cur CURSOR LOCAL STATIC READ_ONLY FORWARD_ONLY FOR SELECT Id FROM @New ORDER BY Id;
        OPEN new_cur;
        FETCH NEXT FROM new_cur INTO @NewChargeId;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC logistics.usp_ContainerCharge_Allocate @NewChargeId, 1;
            FETCH NEXT FROM new_cur INTO @NewChargeId;
        END
        CLOSE new_cur;
        DEALLOCATE new_cur;

        INSERT INTO logistics.ContainerAudit (ContainerId, Action, Details, UserId)
        SELECT n.ContainerId, N'Updated',
               LEFT(N'Charge added (draft): ' + @TypeLabel + N' ' + CAST(@Amount AS NVARCHAR(30)) + N' ' + ISNULL(@CurrencyCode, N'')
                    + N' (copied from ' + @SrcRef + N')', 500),
               @UserId
        FROM @New n;

        IF ISNULL(@Post, 0) = 1
        BEGIN
            DECLARE post_cur CURSOR LOCAL STATIC READ_ONLY FORWARD_ONLY FOR
                SELECT n.Id, c.ContainerRef FROM @New n INNER JOIN logistics.Containers c ON c.Id = n.ContainerId ORDER BY c.ContainerRef;
            OPEN post_cur;
            FETCH NEXT FROM post_cur INTO @NewChargeId, @Ref;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                EXEC logistics.usp_ContainerCharge_Post @Id = @NewChargeId, @UserId = @UserId;
                FETCH NEXT FROM post_cur INTO @NewChargeId, @Ref;
            END
            CLOSE post_cur;
            DEALLOCATE post_cur;
            SET @Ref = NULL;
        END

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        DECLARE @ErrNo INT = ERROR_NUMBER(), @ErrMsg NVARCHAR(2048) = ERROR_MESSAGE();
        IF @ErrNo >= 50000 AND @Ref IS NOT NULL
        BEGIN
            SET @ErrMsg = LEFT(@Ref + N': ' + @ErrMsg, 2048);
            THROW @ErrNo, @ErrMsg, 1;
        END;
        THROW;
    END CATCH

    SELECT ch.Id, ch.ContainerId, c.ContainerRef, c.ContainerNo, ch.GroupId, ch.Amount, ch.AmountBase, ch.AllocationMethod, ch.Status, ch.RowVersion
    FROM @New n
    INNER JOIN logistics.ContainerCharges ch ON ch.Id = n.Id
    INNER JOIN logistics.Containers c        ON c.Id = ch.ContainerId
    ORDER BY c.ContainerRef;
END
GO

-- Re-created (124) from the body of script 113: the BIVAC Out of a BIVAC charge is posted FIRST (it was last), so that an
-- amount nobody typed is the cost of the piece taken when the charge is allocated, enters the cost and is paid.

CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_Post
    @Id         INT       = NULL,
    @Ids        logistics.tvp_IdList READONLY,
    @RowVersion BINARY(8) = NULL,     -- checked with @Id only
    @UserId     INT       = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @List TABLE (Id INT PRIMARY KEY);
    INSERT INTO @List (Id) SELECT Id FROM @Ids;
    IF @Id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM @List WHERE Id = @Id) INSERT INTO @List (Id) VALUES (@Id);
    IF NOT EXISTS (SELECT 1 FROM @List) THROW 70000, 'Select at least one charge.', 1;
    IF @Id IS NOT NULL AND @RowVersion IS NOT NULL AND NOT EXISTS (SELECT 1 FROM logistics.ContainerCharges WHERE Id = @Id AND RowVersion = @RowVersion)
        THROW 70004, 'This charge was modified by another user. Reload the page and try again.', 1;

    DECLARE @Msg NVARCHAR(400);
    SELECT TOP (1) @Msg = CASE WHEN ch.Id IS NULL THEN N'A selected charge no longer exists.'
                               WHEN ch.Status <> 1 THEN N'A charge of container ' + c.ContainerRef + N' is not a draft.'
                               ELSE N'Container ' + c.ContainerRef + N' is closed or cancelled.' END
    FROM @List x
    LEFT JOIN logistics.ContainerCharges ch ON ch.Id = x.Id
    LEFT JOIN logistics.Containers c        ON c.Id = ch.ContainerId
    WHERE ch.Id IS NULL OR ch.Status <> 1 OR c.Status IN (7, 8);
    IF @Msg IS NOT NULL THROW 70010, @Msg, 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- (65) the containers of the charges, held until the commit, before anything is written (see above)
        DECLARE @HeldContainers INT = (SELECT COUNT(*) FROM logistics.Containers c WITH (UPDLOCK, HOLDLOCK)
                                       WHERE c.Id IN (SELECT ch.ContainerId FROM @List x INNER JOIN logistics.ContainerCharges ch ON ch.Id = x.Id));

        DECLARE @ChargeId INT, @ContainerId INT, @CtStatus TINYINT, @Method NVARCHAR(10), @InLanded BIT,
                @AmountBase DECIMAL(18,2), @Ref NVARCHAR(30), @Label NVARCHAR(200), @After BIT;
        DECLARE posts CURSOR LOCAL FAST_FORWARD FOR
            SELECT ch.Id FROM @List x INNER JOIN logistics.ContainerCharges ch ON ch.Id = x.Id ORDER BY ch.ContainerId, ch.Id;
        OPEN posts;
        FETCH NEXT FROM posts INTO @ChargeId;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            -- (65) the container's status as committed: a goods receipt of it has finished (or not begun)
            SELECT @ContainerId = ch.ContainerId, @CtStatus = c.Status, @Method = ch.AllocationMethod, @InLanded = ch.IncludeInLandedCost,
                   @AmountBase = ch.AmountBase, @Ref = c.ContainerRef,
                   @Label = t.ChargeCode + N' ' + t.ChargeName + N' ' + CAST(ch.Amount AS NVARCHAR(30)) + N' ' + cur.CurrencyCode
            FROM logistics.ContainerCharges ch
            INNER JOIN logistics.Containers c WITH (UPDLOCK, HOLDLOCK) ON c.Id = ch.ContainerId
            INNER JOIN purchase.ChargeTypes t    ON t.Id = ch.ChargeTypeId
            INNER JOIN masterdata.Currencies cur ON cur.Id = ch.CurrencyId
            WHERE ch.Id = @ChargeId;

            -- (97, 124) A BIVAC CHARGE TAKES ITS PIECE FIRST: 1 piece of its BIVAC item leaves its warehouse, first in first
            -- out, with a BIVAC Out posted here (Inventory > BIVAC Out shows it, Reference No. the container). An amount
            -- nobody typed becomes what that piece really cost, BEFORE the charge is divided over the container's items,
            -- enters the cost and is paid. Refused with the BIVAC Out's own words (no piece left, a warehouse the user may
            -- not use...), and then nothing of the post is kept.
            IF EXISTS (SELECT 1 FROM logistics.ContainerCharges WHERE Id = @ChargeId AND BivacItemId IS NOT NULL AND BivacOutDocumentId IS NULL)
            BEGIN
                EXEC logistics.usp_ContainerCharge_PostBivacOut @ChargeId, @UserId;
                SELECT @AmountBase = ch.AmountBase,
                       @Label = t.ChargeCode + N' ' + t.ChargeName + N' ' + CAST(ch.Amount AS NVARCHAR(30)) + N' ' + cur.CurrencyCode
                FROM logistics.ContainerCharges ch
                INNER JOIN purchase.ChargeTypes t    ON t.Id = ch.ChargeTypeId
                INNER JOIN masterdata.Currencies cur ON cur.Id = ch.CurrencyId
                WHERE ch.Id = @ChargeId;
            END

            SET @After = CASE WHEN @CtStatus = 6 AND @InLanded = 1 THEN 1 ELSE 0 END;

            IF @InLanded = 1 AND @Method <> N'Manual'
                EXEC logistics.usp_ContainerCharge_Allocate @ChargeId, 0;
            IF @InLanded = 1 AND @Method = N'Manual'
               AND ABS(ISNULL((SELECT SUM(AmountBase) FROM logistics.ContainerChargeAllocations WHERE ChargeId = @ChargeId), 0) - @AmountBase) > 0.01
            BEGIN
                SET @Msg = N'Container ' + @Ref + N': the manual shares of ' + @Label + N' must add up to '
                         + CAST(@AmountBase AS NVARCHAR(30)) + N' (base currency). Edit the charge first.';
                THROW 70013, @Msg, 1;
            END

            UPDATE logistics.ContainerCharges
            SET Status = 2, PostedAtUtc = SYSUTCDATETIME(), PostedBy = @UserId, AdjustedAfterOffload = @After,
                UpdatedAtUtc = SYSUTCDATETIME(), UpdatedBy = @UserId
            WHERE Id = @ChargeId;

            EXEC logistics.usp_Container_RecalcCosts @ContainerId;
            IF @After = 1 EXEC logistics.usp_ContainerCharge_ApplyCost @ChargeId, 1, @UserId;

            -- (102) A DEDUCTION NEVER TAKES A COST BELOW ZERO: not a line's value with its charges (its FOB x the pieces,
            -- received or loaded, plus every posted charge on it) and, after the receipt, not the item's average cost.
            -- Refused here, inside the post's transaction, so nothing of it is kept.
            IF @AmountBase < 0
            BEGIN
                SET @Msg = NULL;
                SELECT TOP (1) @Msg = N'Container ' + @Ref + N': this deduction would bring ' + i.ItemCode + N' below zero ('
                                    + CAST(CAST(cl.FobCostBase * ISNULL(cl.ReceivedQuantityBase, cl.QuantityBase) + cl.ChargesBase AS DECIMAL(18,2)) AS NVARCHAR(30))
                                    + N' with its charges). Lower the deduction or allocate it differently.'
                FROM logistics.ContainerLines cl
                INNER JOIN inventory.Items i ON i.Id = cl.ItemId
                WHERE cl.ContainerId = @ContainerId AND cl.FobCostBase IS NOT NULL
                  AND cl.FobCostBase * ISNULL(cl.ReceivedQuantityBase, cl.QuantityBase) + ISNULL(cl.ChargesBase, 0) < 0
                ORDER BY cl.LineNumber;
                IF @Msg IS NOT NULL THROW 70013, @Msg, 1;

                IF @After = 1
                BEGIN
                    SELECT TOP (1) @Msg = N'Container ' + @Ref + N': this deduction would bring the average cost of ' + i.ItemCode
                                        + N' below zero (' + CAST(CAST(i.AverageCost AS DECIMAL(18,2)) AS NVARCHAR(30)) + N'). Lower the deduction.'
                    FROM inventory.Items i
                    WHERE i.AverageCost < 0
                      AND i.Id IN (SELECT cl.ItemId FROM logistics.ContainerChargeAllocations a
                                   INNER JOIN logistics.ContainerLines cl ON cl.Id = a.ContainerLineId
                                   WHERE a.ChargeId = @ChargeId)
                    ORDER BY i.ItemCode;
                    IF @Msg IS NOT NULL THROW 70013, @Msg, 1;
                END
            END

            INSERT INTO logistics.ContainerAudit (ContainerId, Action, Details, UserId)
            VALUES (@ContainerId, N'Updated', LEFT(N'Charge posted: ' + @Label
                                                   + CASE WHEN @After = 1 THEN N' (after receipt: item costs adjusted)' ELSE N'' END
                                                   + ISNULL((SELECT N' (BIVAC Out ' + d.DocumentNumber + N')'
                                                             FROM logistics.ContainerCharges x
                                                             INNER JOIN inventory.StockDocuments d ON d.Id = x.BivacOutDocumentId
                                                             WHERE x.Id = @ChargeId), N''), 500), @UserId);

            FETCH NEXT FROM posts INTO @ChargeId;
        END
        CLOSE posts;
        DEALLOCATE posts;

        -- (113) A CASH CHARGE PAYS FOR ITSELF, through the supplier payment module: one payment for the charges of a group
        -- posted together, posted now. Refused, nothing of the post is kept.
        DECLARE @Paid logistics.tvp_IdList;
        INSERT INTO @Paid (Id) SELECT Id FROM @List;
        EXEC logistics.usp_ContainerCharge_PayCash @Paid, @UserId;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

-- Re-created (124) from the body of script 113: + IsBivacType and the BIVAC charge's warehouse, typed flag and first in
-- first out cost. Nothing else changes.

CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_Get
    @Id INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT ch.Id, ch.ContainerId, c.ContainerRef, c.ContainerNo, c.Status AS ContainerStatus,
           ch.MovementId, m.MovementNo, ch.GroupId,
           ch.ChargeTypeId, t.ChargeCode, t.ChargeName, ch.Description, ch.ProviderPartyId, pp.PartyName AS ProviderName, ch.Reference,
           ch.ChargeDate, ch.CurrencyId, cur.CurrencyCode, ch.RateType, ch.ExchangeRate, ch.Amount, ch.AmountBase,
           ch.AllocationMethod, ch.IncludeInLandedCost, ch.Status, ch.AppliedAtOffload, ch.AdjustedAfterOffload, ch.Notes,
           ch.PostedAtUtc, pu.FullName AS PostedByName, ch.CancelledAtUtc, xu.FullName AS CancelledByName, ch.CancelReason,
           ch.CreatedAtUtc, cu.FullName AS CreatedByName, ch.UpdatedAtUtc, uu.FullName AS UpdatedByName, ch.RowVersion,
           -- (47) supplier payments: posted charges only (NULL otherwise)
           PaidAmount = pst.PaidAmount, OutstandingAmount = pst.OutstandingAmount, PaymentStatus = pst.PaymentStatus,
           -- (97) a BIVAC charge: its BIVAC item, and the BIVAC Out its posting made
           ch.BivacItemId, BivacItemCode = bi.ItemCode, BivacItemName = bi.ItemName,
           ch.BivacOutDocumentId, BivacOutNumber = bo.DocumentNumber, BivacOutStatus = bo.Status,
           -- (124) the tick of its type; where its piece is (to be) taken from, whether its amount was typed, what the
           --       piece cost (posted), and on a draft what the oldest piece of that warehouse costs now
           IsBivacType = t.IsBivac,
           BivacWarehouseId = bw.WarehouseId, BivacWarehouseCode = bw.WarehouseCode, BivacWarehouseName = bw.WarehouseName,
           ch.BivacCostTyped, ch.BivacFifoCostBase,
           BivacProposedCostBase = CAST(ROUND(bf.UnitCostBase, 2) AS DECIMAL(18,2)), BivacAvailableBase = bf.AvailableBase,
           BivacOldestDate = CAST(bf.OldestDate AS DATE),
           -- (113) how it is paid, and the payment a cash charge made
           ch.PaymentType, ch.PaymentMethodId, PaymentMethodName = pm.MethodName, ch.PaymentAccountId,
           PaymentAccountCode = pa.AccountCode, PaymentAccountName = pa.AccountName, ch.PaymentReference,
           CashPaymentId = cp.Id, CashPaymentNumber = cp.PaymentNumber
    FROM logistics.ContainerCharges ch
    LEFT  JOIN inventory.Items bi          ON bi.Id = ch.BivacItemId
    LEFT  JOIN masterdata.PaymentMethods pm   ON pm.Id = ch.PaymentMethodId
    LEFT  JOIN masterdata.CashBankAccounts pa ON pa.Id = ch.PaymentAccountId
    OUTER APPLY (SELECT TOP (1) p.Id, p.PaymentNumber FROM purchase.PaymentAllocations a
                 INNER JOIN purchase.Payments p ON p.Id = a.PaymentId
                 WHERE a.ContainerChargeId = ch.Id AND a.RemovedAtUtc IS NULL AND p.Status = 2 AND p.FromChargePost = 1) cp
    LEFT  JOIN inventory.StockDocuments bo ON bo.Id = ch.BivacOutDocumentId
    OUTER APPLY (SELECT x.WarehouseId, x.WarehouseCode, x.WarehouseName
                 FROM logistics.fn_Container_BivacWarehouse(ch.ContainerId, ch.BivacWarehouseId) x
                 WHERE ch.BivacItemId IS NOT NULL) bw                                                             -- (124)
    OUTER APPLY (SELECT f.UnitCostBase, f.AvailableBase, f.OldestDate
                 FROM inventory.fn_Fifo_Cost(ch.BivacItemId, bw.WarehouseId, 0, 1) f
                 WHERE ch.Status = 1 AND ch.BivacItemId IS NOT NULL AND bw.WarehouseId IS NOT NULL) bf             -- (124)
    OUTER APPLY logistics.fn_ContainerChargeSettlement(ch.Id) pst
    INNER JOIN logistics.Containers c    ON c.Id = ch.ContainerId
    INNER JOIN purchase.ChargeTypes t    ON t.Id = ch.ChargeTypeId
    INNER JOIN masterdata.Currencies cur ON cur.Id = ch.CurrencyId
    LEFT  JOIN masterdata.Parties pp     ON pp.Id = ch.ProviderPartyId
    LEFT  JOIN logistics.Movements m     ON m.Id = ch.MovementId
    LEFT  JOIN security.Users pu ON pu.Id = ch.PostedBy
    LEFT  JOIN security.Users xu ON xu.Id = ch.CancelledBy
    LEFT  JOIN security.Users cu ON cu.Id = ch.CreatedBy
    LEFT  JOIN security.Users uu ON uu.Id = ch.UpdatedBy
    WHERE ch.Id = @Id;

    SELECT cl.Id AS ContainerLineId, cl.LineNumber, cl.ItemId, i.ItemCode, i.ItemName,
           QuantityBase = ISNULL(cl.ReceivedQuantityBase, cl.QuantityBase),
           a.Basis, AmountBase = ISNULL(a.AmountBase, 0), IsManual = ISNULL(a.IsManual, 0),
           PerUnitBase = ISNULL(a.AmountBase, 0) / NULLIF(ISNULL(cl.ReceivedQuantityBase, cl.QuantityBase), 0)
    FROM logistics.ContainerCharges ch
    INNER JOIN logistics.ContainerLines cl ON cl.ContainerId = ch.ContainerId
    INNER JOIN inventory.Items i           ON i.Id = cl.ItemId
    LEFT  JOIN logistics.ContainerChargeAllocations a ON a.ChargeId = ch.Id AND a.ContainerLineId = cl.Id
    WHERE ch.Id = @Id
    ORDER BY cl.LineNumber;

    SELECT a.Id, a.ContainerId, a.MovementId, a.AttachmentTypeId, at.Category, at.SubType,
           IsOther = CAST(CASE WHEN at.Id IS NULL OR (at.SubType = N'Other' AND at.Category IN (N'Other', N'General')) THEN 1 ELSE 0 END AS BIT),   -- (67)
           a.FileId, f.FileName, f.ContentType, f.SizeBytes, a.Note, a.DocumentDate, a.CreatedAtUtc, u.FullName AS CreatedByName
    FROM logistics.ContainerAttachments a
    INNER JOIN logistics.Files f ON f.Id = a.FileId
    LEFT  JOIN masterdata.AttachmentTypes at ON at.Id = a.AttachmentTypeId
    LEFT  JOIN security.Users u ON u.Id = a.CreatedBy
    WHERE a.ChargeId = @Id
    ORDER BY a.CreatedAtUtc DESC;

    SELECT g.Id, g.ContainerId, c.ContainerRef, c.ContainerNo, g.Amount, g.AmountBase, g.Status, g.RowVersion
    FROM logistics.ContainerCharges ch
    INNER JOIN logistics.ContainerCharges g ON g.GroupId = ch.GroupId AND g.Id <> ch.Id
    INNER JOIN logistics.Containers c       ON c.Id = g.ContainerId
    WHERE ch.Id = @Id AND ch.GroupId IS NOT NULL
    ORDER BY c.ContainerRef;
END
GO

-- Re-created (124) from the body of script 118: + a BIVAC draft is previewed at the cost of the piece it will take, and
-- says before the click when no piece is left for it. Nothing else changes.

CREATE OR ALTER PROCEDURE logistics.usp_ContainerCharge_PostPreview
    @Ids logistics.tvp_IdList READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @@TRANCOUNT > 0 THROW 70000, 'The post preview runs outside a transaction.', 1;

    DECLARE @Out TABLE (ChargeId INT PRIMARY KEY, AfterReceipt BIT NOT NULL, ReceivedBase DECIMAL(18,6) NULL,
                        InStockBase DECIMAL(18,6) NULL, ToStockBase DECIMAL(18,2) NULL, ToCostOfSalesBase DECIMAL(18,2) NULL,
                        Problem NVARCHAR(400) NULL);
    DECLARE @Share TABLE (LineId INT PRIMARY KEY, ItemId INT, Delta DECIMAL(18,2), Inv DECIMAL(18,2),
                          Received DECIMAL(18,6), Remaining DECIMAL(18,6));

    -- the charges, read once into a table variable: the loop below rolls a transaction back for each, and a table
    -- variable (unlike a cursor, closed by a rollback where CURSOR_CLOSE_ON_COMMIT is on) keeps its rows through it
    DECLARE @List TABLE (Seq INT IDENTITY(1,1) PRIMARY KEY, ChargeId INT NOT NULL, Status TINYINT NOT NULL, CtStatus TINYINT NOT NULL,
                         Ref NVARCHAR(30) NOT NULL, Method NVARCHAR(10) NOT NULL, InLanded BIT NOT NULL, AmountBase DECIMAL(18,2) NOT NULL,
                         Label NVARCHAR(200) NOT NULL,
                         BivacItemId INT NULL, BivacWarehouseId INT NULL, BivacTyped BIT NOT NULL DEFAULT (0), BivacSkipped INT NOT NULL DEFAULT (0),
                         BivacProblem NVARCHAR(400) NULL, PostAmountBase DECIMAL(18,2) NULL);
    INSERT INTO @List (ChargeId, Status, CtStatus, Ref, Method, InLanded, AmountBase, Label, BivacItemId, BivacWarehouseId, BivacTyped)
    SELECT ch.Id, ch.Status, c.Status, c.ContainerRef, ch.AllocationMethod, ch.IncludeInLandedCost, ch.AmountBase,
           t.ChargeCode + N' ' + t.ChargeName + N' ' + CAST(ch.Amount AS NVARCHAR(30)) + N' ' + cur.CurrencyCode,
           CASE WHEN ch.Status = 1 AND ch.BivacOutDocumentId IS NULL THEN ch.BivacItemId END,
           (SELECT bw.WarehouseId FROM logistics.fn_Container_BivacWarehouse(ch.ContainerId, ch.BivacWarehouseId) bw),
           ch.BivacCostTyped
    FROM (SELECT DISTINCT Id FROM @Ids) x
    INNER JOIN logistics.ContainerCharges ch ON ch.Id = x.Id
    INNER JOIN logistics.Containers c        ON c.Id = ch.ContainerId
    INNER JOIN purchase.ChargeTypes t        ON t.Id = ch.ChargeTypeId
    INNER JOIN masterdata.Currencies cur     ON cur.Id = ch.CurrencyId
    ORDER BY ch.ContainerId, ch.Id;

    -- (124) A BIVAC DRAFT TAKES ITS PIECE WHEN IT IS POSTED: the charges listed take the pieces of a warehouse one after the
    --       other, in the post's order. PostAmountBase = what the charge will be posted at (an amount nobody typed becomes
    --       the cost of its piece); no piece left for it there, or no warehouse: the post's refusal.
    UPDATE l SET BivacSkipped = x.Skipped
    FROM @List l
    INNER JOIN (SELECT Seq, Skipped = ROW_NUMBER() OVER (PARTITION BY BivacItemId, BivacWarehouseId ORDER BY Seq) - 1
                FROM @List WHERE BivacItemId IS NOT NULL AND BivacWarehouseId IS NOT NULL) x ON x.Seq = l.Seq;
    UPDATE l
    SET PostAmountBase = CASE WHEN l.BivacItemId IS NULL OR l.BivacTyped = 1 THEN l.AmountBase ELSE ISNULL(ROUND(f.UnitCostBase, 2), l.AmountBase) END,
        BivacProblem = CASE WHEN l.BivacItemId IS NULL THEN NULL
                            WHEN l.BivacWarehouseId IS NULL
                                THEN N'Container ' + l.Ref + N' has no warehouse to take its BIVAC from (active, at the bottom of the tree): choose the warehouse on the charge, or set the container''s warehouse.'
                            WHEN ISNULL(f.CoveredBase, 0) < 1
                                THEN N'Container ' + l.Ref + N': no piece of ' + (SELECT ItemCode FROM inventory.Items WHERE Id = l.BivacItemId) + N' is left in '
                                     + (SELECT WarehouseCode FROM masterdata.Warehouses WHERE Id = l.BivacWarehouseId) + N' for its BIVAC charge'
                                     + CASE WHEN l.BivacSkipped > 0 THEN N' (the charges before it take the ' + CAST(ISNULL(f.AvailableBase, 0) AS NVARCHAR(10)) + N' there)' ELSE N'' END
                                     + N'. Receive the BIVAC with an Inventory In, or choose another warehouse on the charge.' END
    FROM @List l
    OUTER APPLY (SELECT c.UnitCostBase, c.CoveredBase, c.AvailableBase
                 FROM inventory.fn_Fifo_Cost(l.BivacItemId, l.BivacWarehouseId, l.BivacSkipped, 1) c
                 WHERE l.BivacItemId IS NOT NULL AND l.BivacWarehouseId IS NOT NULL) f;

    DECLARE @Seq INT = 1, @Last INT = (SELECT MAX(Seq) FROM @List),
            @ChargeId INT, @Status TINYINT, @CtStatus TINYINT, @Ref NVARCHAR(30), @Method NVARCHAR(10), @InLanded BIT,
            @AmountBase DECIMAL(18,2), @Label NVARCHAR(200), @After BIT, @Problem NVARCHAR(400), @PostAmount DECIMAL(18,2);
    WHILE @Seq <= @Last
    BEGIN
        SELECT @ChargeId = ChargeId, @Status = Status, @CtStatus = CtStatus, @Ref = Ref, @Method = Method, @InLanded = InLanded,
               @AmountBase = AmountBase, @Label = Label, @PostAmount = PostAmountBase
        FROM @List WHERE Seq = @Seq;

        SET @After = CASE WHEN @Status = 1 AND @CtStatus = 6 AND @InLanded = 1 THEN 1 ELSE 0 END;
        -- the post's refusals of a charge it cannot take, in its words
        SET @Problem = CASE WHEN @Status <> 1 THEN N'A charge of container ' + @Ref + N' is not a draft.'
                            WHEN @CtStatus IN (7, 8) THEN N'Container ' + @Ref + N' is closed or cancelled.'
                            ELSE (SELECT BivacProblem FROM @List WHERE Seq = @Seq) END;                       -- (124)
        DELETE FROM @Share;

        IF @After = 1 AND @Problem IS NULL
        BEGIN
            BEGIN TRY
                BEGIN TRANSACTION;

                -- (124) a BIVAC draft nobody priced: divided at the cost of the piece it will take
                IF @PostAmount <> @AmountBase
                BEGIN
                    UPDATE logistics.ContainerCharges SET Amount = @PostAmount, AmountBase = @PostAmount WHERE Id = @ChargeId;
                    SET @AmountBase = @PostAmount;
                END

                IF @Method <> N'Manual'
                    EXEC logistics.usp_ContainerCharge_Allocate @ChargeId, 0;
                ELSE IF ABS(ISNULL((SELECT SUM(AmountBase) FROM logistics.ContainerChargeAllocations WHERE ChargeId = @ChargeId), 0) - @AmountBase) > 0.01
                    SET @Problem = N'Container ' + @Ref + N': the manual shares of ' + @Label + N' must add up to '
                                 + CAST(@AmountBase AS NVARCHAR(30)) + N' (base currency). Edit the charge first.';

                IF @Problem IS NULL
                    INSERT INTO @Share (LineId, ItemId, Delta, Inv, Received, Remaining)
                    SELECT s.LineId, s.ItemId, s.Delta, s.Inv, s.Received, s.Remaining
                    FROM logistics.fn_ContainerCharge_StockShare(@ChargeId, 1) s;

                ROLLBACK TRANSACTION;
            END TRY
            BEGIN CATCH
                IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
                IF ERROR_NUMBER() < 50000 THROW;                     -- not a business refusal: the caller hears it
                SET @Problem = LEFT(ERROR_MESSAGE(), 400);
            END CATCH
        END

        INSERT INTO @Out (ChargeId, AfterReceipt, ReceivedBase, InStockBase, ToStockBase, ToCostOfSalesBase, Problem)
        SELECT @ChargeId, @After,
               CASE WHEN @After = 1 AND @Problem IS NULL THEN ISNULL((SELECT SUM(i.Received) FROM (SELECT DISTINCT ItemId, Received FROM @Share) i), 0) END,
               CASE WHEN @After = 1 AND @Problem IS NULL THEN ISNULL((SELECT SUM(i.Remaining) FROM (SELECT DISTINCT ItemId, Remaining FROM @Share) i), 0) END,
               CASE WHEN @After = 1 AND @Problem IS NULL THEN ISNULL((SELECT SUM(Inv) FROM @Share), 0) END,
               CASE WHEN @After = 1 AND @Problem IS NULL THEN ISNULL((SELECT SUM(Delta - Inv) FROM @Share), 0) END,
               @Problem;

        SET @Seq += 1;
    END

    SELECT o.ChargeId, ch.ContainerId, c.ContainerRef, t.ChargeCode, t.ChargeName,
           AmountBase = ISNULL(l.PostAmountBase, ch.AmountBase),                                             -- (124) as it will be posted
           o.AfterReceipt,
           o.ReceivedBase, o.InStockBase, o.ToStockBase, o.ToCostOfSalesBase, o.Problem,
           IsBivac = CAST(CASE WHEN l.BivacItemId IS NOT NULL THEN 1 ELSE 0 END AS BIT),                     -- (124)
           BivacWarehouseCode = (SELECT WarehouseCode FROM masterdata.Warehouses WHERE Id = l.BivacWarehouseId)
    FROM @Out o
    INNER JOIN @List l                       ON l.ChargeId = o.ChargeId
    INNER JOIN logistics.ContainerCharges ch ON ch.Id = o.ChargeId
    INNER JOIN logistics.Containers c        ON c.Id = ch.ContainerId
    INNER JOIN purchase.ChargeTypes t        ON t.Id = ch.ChargeTypeId
    ORDER BY c.ContainerRef, o.ChargeId;
END
GO

/* ================================================================== 9. The Dashboard: the stock value without the BIVAC items */

-- Re-created (124) from the body of script 117: the inventory value and the items in stock leave the BIVAC items out.

CREATE OR ALTER PROCEDURE reporting.usp_Dashboard_Summary
    @BranchId INT  = NULL,
    @From     DATE,
    @To       DATE,
    @PrevFrom DATE,
    @PrevTo   DATE,
    @Today    DATE = NULL,
    @WarehouseId INT = NULL   -- (117)
AS
BEGIN
    SET NOCOUNT ON;

    -- (117) THE WAREHOUSE CHOSEN, AND THE WAREHOUSES UNDER IT (a parent is a group, not a place). Empty: no warehouse filter.
    DECLARE @Wh TABLE (Id INT NOT NULL PRIMARY KEY);
    IF @WarehouseId IS NOT NULL
        INSERT INTO @Wh (Id) SELECT s.Id FROM masterdata.fn_Warehouse_Subtree(@WarehouseId) s;
    IF @Today IS NULL SET @Today = CAST(SYSUTCDATETIME() AS DATE);

    /* 1 ---------------------------------------------------------------------------- sales */
    SELECT SalesBase           = CONVERT(DECIMAL(18,2), ISNULL(SUM(CASE WHEN d.DocumentDate BETWEEN @From AND @To THEN x.Sign * d.TotalAmountBase END), 0)),
           GrossProfitBase     = ISNULL(SUM(CASE WHEN d.DocumentDate BETWEEN @From AND @To THEN x.Sign * d.TotalGrossProfitBase END), 0),
           InvoiceCount        = ISNULL(SUM(CASE WHEN d.DocumentDate BETWEEN @From AND @To AND x.Sign = 1 THEN 1 END), 0),
           PrevSalesBase       = ISNULL(SUM(CASE WHEN d.DocumentDate BETWEEN @PrevFrom AND @PrevTo THEN x.Sign * d.TotalAmountBase END), 0),
           PrevGrossProfitBase = ISNULL(SUM(CASE WHEN d.DocumentDate BETWEEN @PrevFrom AND @PrevTo THEN x.Sign * d.TotalGrossProfitBase END), 0)
    FROM sales.SalesDocuments d
    INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
    CROSS APPLY (SELECT Sign = CASE t.Code WHEN N'SINV' THEN 1 WHEN N'SRET' THEN -1 ELSE 0 END) x
    WHERE d.Status = 2 AND x.Sign <> 0
      AND (@BranchId IS NULL OR d.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
      AND (d.DocumentDate BETWEEN @From AND @To OR d.DocumentDate BETWEEN @PrevFrom AND @PrevTo);

    /* 2 ---------------------------------------------------------------------------- receivables */
    SELECT OutstandingBase = CONVERT(DECIMAL(18,2), ISNULL(SUM(s.OutstandingAmount / NULLIF(d.ExchangeRate, 0)), 0)),
           OverdueBase     = CONVERT(DECIMAL(18,2), ISNULL(SUM(CASE WHEN d.DueDate < @Today THEN s.OutstandingAmount / NULLIF(d.ExchangeRate, 0) END), 0)),
           OpenCount       = COUNT(*),
           OverdueCount    = ISNULL(SUM(CASE WHEN d.DueDate < @Today THEN 1 END), 0)
    FROM sales.SalesDocuments d
    INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code = N'SINV'
    CROSS APPLY sales.fn_InvoiceSettlement(d.Id) s
    WHERE d.Status = 2 AND s.OutstandingAmount > 0.005
      AND (@BranchId IS NULL OR d.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id));

    /* 3 ---------------------------------------------------------------------------- payables */
    SELECT InvoicesBase = (SELECT CONVERT(DECIMAL(18,2), ISNULL(SUM(s.OutstandingAmount / NULLIF(d.ExchangeRate, 0)), 0))
                           FROM purchase.PurchaseDocuments d
                           INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code = N'PINV'
                           CROSS APPLY purchase.fn_InvoiceSettlement(d.Id) s
                           WHERE d.Status = 2 AND s.OutstandingAmount > 0.005
                             AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                             AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM purchase.PurchaseDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))),
           InvoiceCount = (SELECT COUNT(*)
                           FROM purchase.PurchaseDocuments d
                           INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code = N'PINV'
                           CROSS APPLY purchase.fn_InvoiceSettlement(d.Id) s
                           WHERE d.Status = 2 AND s.OutstandingAmount > 0.005
                             AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                             AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM purchase.PurchaseDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))),
           ChargesBase  = (SELECT CONVERT(DECIMAL(18,2), ISNULL(SUM(s.OutstandingAmount / NULLIF(c.ExchangeRate, 0)), 0))
                           FROM logistics.ContainerCharges c
                           INNER JOIN logistics.Containers k ON k.Id = c.ContainerId
                           CROSS APPLY logistics.fn_ContainerChargeSettlement(c.Id) s
                           WHERE c.Status = 2 AND s.OutstandingAmount > 0.005
                             AND (@BranchId IS NULL OR k.BranchId = @BranchId)
                             AND (@WarehouseId IS NULL OR k.WarehouseId IN (SELECT Id FROM @Wh))),
           ChargeCount  = (SELECT COUNT(*)
                           FROM logistics.ContainerCharges c
                           INNER JOIN logistics.Containers k ON k.Id = c.ContainerId
                           CROSS APPLY logistics.fn_ContainerChargeSettlement(c.Id) s
                           WHERE c.Status = 2 AND s.OutstandingAmount > 0.005
                             AND (@BranchId IS NULL OR k.BranchId = @BranchId)
                             AND (@WarehouseId IS NULL OR k.WarehouseId IN (SELECT Id FROM @Wh)));

    /* the stock of every item in every warehouse of the branch, used by 4 and 7 */
    DECLARE @Stock TABLE (ItemId INT NOT NULL, WarehouseId INT NOT NULL, OnHand INT NOT NULL, PRIMARY KEY (ItemId, WarehouseId));
    INSERT INTO @Stock (ItemId, WarehouseId, OnHand)
    SELECT m.ItemId, m.WarehouseId, SUM(m.QuantityBase)
    FROM inventory.StockMovements m
    INNER JOIN masterdata.Warehouses w ON w.Id = m.WarehouseId
    WHERE (@BranchId IS NULL OR w.BranchId = @BranchId)
    GROUP BY m.ItemId, m.WarehouseId;

    /* 4 ---------------------------------------------------------------------------- inventory */
    SELECT ValueBase    = CONVERT(DECIMAL(18,2), ISNULL(SUM(CASE WHEN s.OnHand > 0 THEN s.OnHand * ISNULL(i.AverageCost, 0) END), 0)),
           ItemsInStock = COUNT(DISTINCT CASE WHEN s.OnHand > 0 THEN s.ItemId END)
    FROM @Stock s
    INNER JOIN inventory.Items i ON i.Id = s.ItemId
    WHERE (@WarehouseId IS NULL OR s.WarehouseId IN (SELECT Id FROM @Wh))   -- (117)
      AND i.IsBivac = 0;                                                    -- (124) as Stock Valuation, which leaves them out unless asked

    /* 5 ---------------------------------------------------------------------------- on the way */
    -- (72) STILL TO RECEIVE, THE GOODS RECEIPTS' WAY (script 65), in the three parts of the "Outstanding order" and
    --      "Transit" of Shortages (rule 25), each for the reader who may see where it comes from (the API trims them):
    --      OnOrderPieces    the order lines' OutstandingBase (ordered - received - settled short on an open order,
    --                       invoiced - received - short on a closed one; ReceivedQuantityBase is what was INVOICED, which
    --                       no longer brings goods in), less the pieces of the line travelling in containers that left
    --                       the supplier (In Transit, At Port, Cleared), which InTransitPieces counts: the two add up
    --                       without counting a piece twice. The orders only, like the item's "still to come".
    --      OutstandingPieces the same, the travelling pieces included: the "on order" the API shows instead to a reader
    --                       who may not see the containers, so those pieces do not drop out of sight with InTransitPieces.
    --      InvoicedNotReceivedPieces the posted invoices WITHOUT an order whose goods come with goods receipts, invoiced -
    --                       received (InvPending of fn_Shortage_Live): before the switch they were stock as soon as the
    --                       invoice was posted; now they wait for a goods receipt. Never in a container (an invoice
    --                       without an order cannot have one), so nothing to take off.
    --      OpenOrders       the orders with something still to receive; the invoices are not orders.
    --      The branch filter takes a document's branch, and a container's for the pieces it carries (where they will be
    --      received): over every branch each piece counts once.
    DECLARE @OnOrder TABLE (OrderId INT NOT NULL, Outstanding INT NOT NULL, Pieces INT NOT NULL);
    INSERT INTO @OnOrder (OrderId, Outstanding, Pieces)
    SELECT d.Id, p.OutstandingBase, CASE WHEN p.OutstandingBase > tr.Travelling THEN p.OutstandingBase - tr.Travelling ELSE 0 END
    FROM purchase.PurchaseDocuments d
    INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code = N'PO'
    CROSS APPLY purchase.fn_PoLine_Progress(d.Id) p
    CROSS APPLY (SELECT Travelling = ISNULL((SELECT SUM(cl.QuantityBase - ISNULL(cl.ReceivedQuantityBase, 0))
                                             FROM logistics.ContainerLines cl
                                             INNER JOIN logistics.Containers c ON c.Id = cl.ContainerId
                                             WHERE cl.PoLineId = p.PoLineId AND c.Status IN (3, 4, 5)), 0)) tr
    WHERE d.Status IN (2, 4) AND p.OutstandingBase > 0   -- a closed order still brings what was invoiced and not received
      AND (@BranchId IS NULL OR d.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM purchase.PurchaseDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.Id = p.PoLineId));

    SELECT OnOrderPieces = (SELECT ISNULL(SUM(o.Pieces), 0) FROM @OnOrder o),
           OpenOrders    = (SELECT COUNT(DISTINCT o.OrderId) FROM @OnOrder o),
           OutstandingPieces = (SELECT ISNULL(SUM(o.Outstanding), 0) FROM @OnOrder o),
           InvoicedNotReceivedPieces = (SELECT ISNULL(SUM(l.QuantityBase - l.ReceivedQuantityBase), 0)
                                        FROM purchase.PurchaseDocumentLines l
                                        INNER JOIN purchase.PurchaseDocuments d ON d.Id = l.DocumentId
                                        INNER JOIN inventory.DocumentTypes t    ON t.Id = d.DocumentTypeId AND t.Code = N'PINV'
                                        WHERE d.Status IN (2, 4) AND d.UsesGoodsReceipts = 1 AND l.SourceLineId IS NULL
                                          AND l.QuantityBase > l.ReceivedQuantityBase
                                          AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                                          AND (@WarehouseId IS NULL OR l.WarehouseId IN (SELECT Id FROM @Wh))),
           InTransitPieces = (SELECT ISNULL(SUM(cl.QuantityBase - ISNULL(cl.ReceivedQuantityBase, 0)), 0)
                            FROM logistics.ContainerLines cl
                            INNER JOIN logistics.Containers c ON c.Id = cl.ContainerId
                            WHERE c.Status IN (3, 4, 5) AND cl.QuantityBase > ISNULL(cl.ReceivedQuantityBase, 0)
                              AND (@BranchId IS NULL OR c.BranchId = @BranchId)
                              AND (@WarehouseId IS NULL OR c.WarehouseId IN (SELECT Id FROM @Wh))),
           ContainersInTransit = (SELECT COUNT(*) FROM logistics.Containers c
                                  WHERE c.Status IN (3, 4, 5) AND (@BranchId IS NULL OR c.BranchId = @BranchId)
                                                              AND (@WarehouseId IS NULL OR c.WarehouseId IN (SELECT Id FROM @Wh)));

    /* 6 ---------------------------------------------------------------------------- drafts */
    SELECT x.Kind, x.TypeCode, x.DraftCount
    FROM (
        SELECT Kind = N'Sales', TypeCode = t.Code, DraftCount = COUNT(*)
        FROM sales.SalesDocuments d INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
        WHERE d.Status = 1 AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                           AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
        GROUP BY t.Code
        UNION ALL
        SELECT N'Purchase', t.Code, COUNT(*)
        FROM purchase.PurchaseDocuments d INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
        WHERE d.Status = 1 AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                           AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM purchase.PurchaseDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
        GROUP BY t.Code
        UNION ALL
        SELECT N'Inventory', t.Code, COUNT(*)
        FROM inventory.StockDocuments d INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
        WHERE d.Status = 1 AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                           AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM inventory.StockDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
        GROUP BY t.Code
        UNION ALL
        -- (72) goods receipts (script 64): a draft holds goods not in stock yet
        SELECT N'Purchase', N'GRN', COUNT(*) FROM purchase.GoodsReceipts g
        WHERE g.Status = 1 AND (@BranchId IS NULL OR g.BranchId = @BranchId)
                           AND (@WarehouseId IS NULL OR g.WarehouseId IN (SELECT Id FROM @Wh)
                                OR EXISTS (SELECT 1 FROM purchase.GoodsReceiptLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.GoodsReceiptId = g.Id))
        UNION ALL
        SELECT N'Receipt', N'RCPT', COUNT(*) FROM sales.Receipts r
        WHERE r.Status = 1 AND (@BranchId IS NULL OR r.BranchId = @BranchId)
        UNION ALL
        SELECT N'Payment', N'PAY', COUNT(*) FROM purchase.Payments p
        WHERE p.Status = 1 AND (@BranchId IS NULL OR p.BranchId = @BranchId)
    ) x
    WHERE x.DraftCount > 0;

    /* per item: the stock that counts against its minimum (the branch's, or the company's) */
    DECLARE @Item TABLE (ItemId INT PRIMARY KEY, OnHand INT NOT NULL);
    INSERT INTO @Item (ItemId, OnHand)
    SELECT i.Id, ISNULL((SELECT SUM(s.OnHand) FROM @Stock s WHERE s.ItemId = i.Id), 0)
    FROM inventory.Items i
    WHERE i.IsActive = 1 AND i.MinQuantity > 0;

    /* 7 ---------------------------------------------------------------------------- stock alerts */
    SELECT BelowMinimum      = (SELECT COUNT(*) FROM @Item x INNER JOIN inventory.Items i ON i.Id = x.ItemId WHERE x.OnHand < i.MinQuantity),
           NegativeStock     = (SELECT COUNT(*) FROM @Stock s WHERE s.OnHand < 0
                                  AND (@WarehouseId IS NULL OR s.WarehouseId IN (SELECT Id FROM @Wh))),
           OutOfStockSales   = (SELECT COUNT(*) FROM sales.OutOfStockSaleAudit a
                                INNER JOIN sales.SalesDocuments d ON d.Id = a.SalesDocumentId
                                WHERE CAST(a.SoldAtUtc AS DATE) BETWEEN @From AND @To
                                  AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                                  AND (@WarehouseId IS NULL OR a.WarehouseId IN (SELECT Id FROM @Wh)));

    /* 8 ---------------------------------------------------------------------------- below minimum */
    SELECT TOP (5) i.Id AS ItemId, i.ItemCode, i.ItemName, x.OnHand, i.MinQuantity, Missing = i.MinQuantity - x.OnHand
    FROM @Item x INNER JOIN inventory.Items i ON i.Id = x.ItemId
    WHERE x.OnHand < i.MinQuantity
    ORDER BY i.MinQuantity - x.OnHand DESC, i.ItemCode;

    /* 9 ---------------------------------------------------------------------------- containers */
    -- (72) THE FREE TIME STOPS AT THE DELIVERY (edge case 29), as on the container's own page: since goods receipts a
    --      delivered container stays Cleared until its receipt is posted, and the shipping line counts no demurrage once
    --      the box left the port. FreeOver = the last free day passed before the Delivery's end (else before today):
    --      demurrage really ran. FreeNear = not delivered yet, and the last free day is within the week.
    DECLARE @Soon DATE = DATEADD(DAY, 14, @Today), @FreeDayWarning DATE = DATEADD(DAY, 7, @Today);
    SELECT ArrivingSoon    = ISNULL(SUM(CASE WHEN c.Status IN (2, 3) AND c.Eta BETWEEN @Today AND @Soon THEN 1 END), 0),
           AtPort          = ISNULL(SUM(CASE WHEN c.Status = 4 THEN 1 END), 0),
           NearLastFreeDay = ISNULL(SUM(CASE WHEN f.FreeOver = 1 OR f.FreeNear = 1 THEN 1 END), 0)   -- near or past
    FROM logistics.Containers c
    OUTER APPLY logistics.fn_Container_LastDelivery(c.Id) dl
    CROSS APPLY (SELECT FreeOver = CASE WHEN c.Status IN (4, 5) AND c.LastFreeDay IS NOT NULL
                                             AND c.LastFreeDay < ISNULL(dl.EndDate, @Today) THEN 1 ELSE 0 END,
                        FreeNear = CASE WHEN c.Status IN (4, 5) AND c.LastFreeDay IS NOT NULL AND dl.MovementId IS NULL
                                             AND c.LastFreeDay BETWEEN @Today AND @FreeDayWarning THEN 1 ELSE 0 END) f
    WHERE (@BranchId IS NULL OR c.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR c.WarehouseId IN (SELECT Id FROM @Wh));

    /* 10 --------------------------------------------------------------------------- container list */
    -- (72) the free-time reasons with the flags of 9
    SELECT TOP (8) c.Id AS ContainerId, c.ContainerRef, c.ContainerNo, c.Status AS StatusCode, c.Eta, c.LastFreeDay,
           Reason = CASE WHEN f.FreeOver = 1 THEN N'PastLastFreeDay'
                         WHEN f.FreeNear = 1 THEN N'NearLastFreeDay'
                         WHEN c.Status = 4 THEN N'AtPort'
                         ELSE N'ArrivingSoon' END
    FROM logistics.Containers c
    OUTER APPLY logistics.fn_Container_LastDelivery(c.Id) dl
    CROSS APPLY (SELECT FreeOver = CASE WHEN c.Status IN (4, 5) AND c.LastFreeDay IS NOT NULL
                                             AND c.LastFreeDay < ISNULL(dl.EndDate, @Today) THEN 1 ELSE 0 END,
                        FreeNear = CASE WHEN c.Status IN (4, 5) AND c.LastFreeDay IS NOT NULL AND dl.MovementId IS NULL
                                             AND c.LastFreeDay BETWEEN @Today AND @FreeDayWarning THEN 1 ELSE 0 END) f
    WHERE (@BranchId IS NULL OR c.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR c.WarehouseId IN (SELECT Id FROM @Wh))
      AND ((c.Status IN (2, 3) AND c.Eta BETWEEN @Today AND @Soon)
        OR c.Status = 4
        OR f.FreeOver = 1 OR f.FreeNear = 1)
    ORDER BY CASE WHEN f.FreeOver = 1 OR f.FreeNear = 1 THEN c.LastFreeDay ELSE ISNULL(c.Eta, '9999-12-31') END, c.ContainerRef;

    /* 11 --------------------------------------------------------------------------- overdue */
    SELECT TOP (5) d.Id AS DocumentId, d.DocumentNumber, p.PartyName AS ClientName, d.DueDate,
           DaysOverdue = DATEDIFF(DAY, d.DueDate, @Today),
           OutstandingBase = CONVERT(DECIMAL(18,2), s.OutstandingAmount / NULLIF(d.ExchangeRate, 0))
    FROM sales.SalesDocuments d
    INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code = N'SINV'
    INNER JOIN masterdata.Parties p ON p.Id = d.ClientId
    CROSS APPLY sales.fn_InvoiceSettlement(d.Id) s
    WHERE d.Status = 2 AND s.OutstandingAmount > 0.005 AND d.DueDate < @Today
      AND (@BranchId IS NULL OR d.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
    ORDER BY s.OutstandingAmount / NULLIF(d.ExchangeRate, 0) DESC;

    /* 12 --------------------------------------------------------------------------- cheques */
    SELECT PendingCount = COUNT(*), PendingBase = CONVERT(DECIMAL(18,2), ISNULL(SUM(l.AmountBase), 0)),
           DueCount = ISNULL(SUM(CASE WHEN l.ChequeDueDate <= @Today THEN 1 END), 0)
    FROM purchase.PaymentLines l
    INNER JOIN purchase.Payments p ON p.Id = l.PaymentId
    WHERE p.Status = 2 AND l.ClearanceStatus = 1
      AND (@BranchId IS NULL OR p.BranchId = @BranchId);

    /* 13 --------------------------------------------------------------------------- cheque list */
    SELECT TOP (5) p.Id AS PaymentId, p.PaymentNumber, pt.PartyName AS PayeeName, l.ChequeNo, l.ChequeDueDate, l.AmountBase
    FROM purchase.PaymentLines l
    INNER JOIN purchase.Payments p ON p.Id = l.PaymentId
    INNER JOIN masterdata.Parties pt ON pt.Id = p.PayeeId
    WHERE p.Status = 2 AND l.ClearanceStatus = 1
      AND (@BranchId IS NULL OR p.BranchId = @BranchId)
    ORDER BY ISNULL(l.ChequeDueDate, '9999-12-31'), p.PaymentNumber;

    /* 14 --------------------------------------------------------------------------- the base currency the money is in */
    SELECT BaseCurrencyCode = (SELECT TOP (1) CurrencyCode FROM masterdata.Currencies WHERE IsBaseCurrency = 1 ORDER BY Id);
END
GO

-- Re-created (124) from the body of script 117: the stock value by warehouse leaves the BIVAC items out.

CREATE OR ALTER PROCEDURE reporting.usp_Dashboard_Charts
    @BranchId INT = NULL,
    @From     DATE,
    @To       DATE,
    @WarehouseId INT = NULL   -- (117)
AS
BEGIN
    SET NOCOUNT ON;

    -- (117) THE WAREHOUSE CHOSEN, AND THE WAREHOUSES UNDER IT (a parent is a group, not a place). Empty: no warehouse filter.
    DECLARE @Wh TABLE (Id INT NOT NULL PRIMARY KEY);
    IF @WarehouseId IS NOT NULL
        INSERT INTO @Wh (Id) SELECT s.Id FROM masterdata.fn_Warehouse_Subtree(@WarehouseId) s;
    DECLARE @LastMonth DATE = DATEFROMPARTS(YEAR(@To), MONTH(@To), 1);
    DECLARE @FirstMonth DATE = DATEADD(MONTH, -11, @LastMonth);

    /* 1 ---------------------------------------------------------------------------- trend */
    WITH months AS (
        SELECT n = 0, MonthStart = @FirstMonth
        UNION ALL SELECT n + 1, DATEADD(MONTH, 1, MonthStart) FROM months WHERE n < 11
    ),
    sales AS (
        SELECT MonthStart = DATEFROMPARTS(YEAR(d.DocumentDate), MONTH(d.DocumentDate), 1),
               SalesBase = SUM(x.Sign * d.TotalAmountBase), GrossProfitBase = SUM(x.Sign * d.TotalGrossProfitBase)
        FROM sales.SalesDocuments d
        INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
        CROSS APPLY (SELECT Sign = CASE t.Code WHEN N'SINV' THEN 1 WHEN N'SRET' THEN -1 ELSE 0 END) x
        WHERE d.Status = 2 AND x.Sign <> 0 AND d.DocumentDate >= @FirstMonth AND d.DocumentDate < DATEADD(MONTH, 1, @LastMonth)
          AND (@BranchId IS NULL OR d.BranchId = @BranchId)
          AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
        GROUP BY DATEFROMPARTS(YEAR(d.DocumentDate), MONTH(d.DocumentDate), 1)
    ),
    purchases AS (
        SELECT MonthStart = DATEFROMPARTS(YEAR(d.DocumentDate), MONTH(d.DocumentDate), 1),
               PurchasesBase = SUM(x.Sign * d.TotalAmountBase)
        FROM purchase.PurchaseDocuments d
        INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
        CROSS APPLY (SELECT Sign = CASE t.Code WHEN N'PINV' THEN 1 WHEN N'PRET' THEN -1 ELSE 0 END) x
        WHERE d.Status IN (2, 4) AND x.Sign <> 0 AND d.DocumentDate >= @FirstMonth AND d.DocumentDate < DATEADD(MONTH, 1, @LastMonth)
          AND (@BranchId IS NULL OR d.BranchId = @BranchId)
          AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM purchase.PurchaseDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
        GROUP BY DATEFROMPARTS(YEAR(d.DocumentDate), MONTH(d.DocumentDate), 1)
    )
    SELECT m.MonthStart,
           SalesBase       = CONVERT(DECIMAL(18,2), ISNULL(s.SalesBase, 0)),
           GrossProfitBase = CONVERT(DECIMAL(18,2), ISNULL(s.GrossProfitBase, 0)),
           PurchasesBase   = CONVERT(DECIMAL(18,2), ISNULL(p.PurchasesBase, 0))
    FROM months m
    LEFT JOIN sales s ON s.MonthStart = m.MonthStart
    LEFT JOIN purchases p ON p.MonthStart = m.MonthStart
    ORDER BY m.MonthStart;

    /* 2 ---------------------------------------------------------------------------- by family */
    WITH byFamily AS (
        SELECT FamilyName = ISNULL(f.FamilyName, N'No family'),
               SalesBase = SUM(CASE t.Code WHEN N'SRET' THEN -1 ELSE 1 END * l.NetSalesBase)
        FROM sales.SalesDocumentLines l
        INNER JOIN sales.SalesDocuments d ON d.Id = l.DocumentId
        INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code IN (N'SINV', N'SRET')
        INNER JOIN inventory.Items i ON i.Id = l.ItemId
        LEFT JOIN masterdata.ItemFamilies f ON f.Id = i.ItemFamilyId
        WHERE d.Status = 2 AND d.DocumentDate BETWEEN @From AND @To
          AND (@BranchId IS NULL OR d.BranchId = @BranchId)
          AND (@WarehouseId IS NULL OR l.WarehouseId IN (SELECT Id FROM @Wh))
        GROUP BY ISNULL(f.FamilyName, N'No family')
    ),
    ranked AS (SELECT *, r = ROW_NUMBER() OVER (ORDER BY SalesBase DESC, FamilyName) FROM byFamily WHERE SalesBase > 0)
    SELECT Label = CASE WHEN r <= 5 THEN FamilyName ELSE N'Other' END,
           ValueBase = CONVERT(DECIMAL(18,2), SUM(SalesBase))
    FROM ranked
    GROUP BY CASE WHEN r <= 5 THEN FamilyName ELSE N'Other' END, CASE WHEN r <= 5 THEN r ELSE 6 END
    ORDER BY CASE WHEN r <= 5 THEN r ELSE 6 END;

    /* 3 ---------------------------------------------------------------------------- by warehouse */
    WITH byWarehouse AS (
        SELECT w.WarehouseName, ValueBase = SUM(s.OnHand * ISNULL(i.AverageCost, 0))
        FROM (SELECT m.ItemId, m.WarehouseId, OnHand = SUM(m.QuantityBase)
              FROM inventory.StockMovements m GROUP BY m.ItemId, m.WarehouseId) s
        INNER JOIN masterdata.Warehouses w ON w.Id = s.WarehouseId
        INNER JOIN inventory.Items i ON i.Id = s.ItemId
        WHERE s.OnHand > 0 AND (@BranchId IS NULL OR w.BranchId = @BranchId)
                           AND (@WarehouseId IS NULL OR w.Id IN (SELECT Id FROM @Wh))
                           AND i.IsBivac = 0                                    -- (124)
        GROUP BY w.WarehouseName
    ),
    ranked AS (SELECT *, r = ROW_NUMBER() OVER (ORDER BY ValueBase DESC, WarehouseName) FROM byWarehouse WHERE ValueBase > 0)
    SELECT Label = CASE WHEN r <= 5 THEN WarehouseName ELSE N'Other' END,
           ValueBase = CONVERT(DECIMAL(18,2), SUM(ValueBase))
    FROM ranked
    GROUP BY CASE WHEN r <= 5 THEN WarehouseName ELSE N'Other' END, CASE WHEN r <= 5 THEN r ELSE 6 END
    ORDER BY CASE WHEN r <= 5 THEN r ELSE 6 END;

    /* 4 ---------------------------------------------------------------------------- by weekday (1900-01-01 was a Monday) */
    WITH days AS (SELECT DayNo = 1 UNION ALL SELECT DayNo + 1 FROM days WHERE DayNo < 7)
    SELECT dd.DayNo,
           InvoiceCount = ISNULL(SUM(CASE WHEN t.Code = N'SINV' THEN 1 END), 0),
           SalesBase    = CONVERT(DECIMAL(18,2), ISNULL(SUM(CASE t.Code WHEN N'SINV' THEN d.TotalAmountBase WHEN N'SRET' THEN -d.TotalAmountBase END), 0))
    FROM days dd
    LEFT JOIN sales.SalesDocuments d
           ON DATEDIFF(DAY, '19000101', d.DocumentDate) % 7 + 1 = dd.DayNo
          AND d.Status = 2 AND d.DocumentDate BETWEEN @From AND @To
          AND (@BranchId IS NULL OR d.BranchId = @BranchId)
          AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
    LEFT JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code IN (N'SINV', N'SRET')
    GROUP BY dd.DayNo
    ORDER BY dd.DayNo;
END
GO

-- Re-created (124) from the body of script 117: the slow-moving stock leaves the BIVAC items out.

CREATE OR ALTER PROCEDURE reporting.usp_Dashboard_Insights
    @BranchId INT  = NULL,
    @From     DATE,
    @To       DATE,
    @Today    DATE = NULL,
    @WarehouseId INT = NULL   -- (117)
AS
BEGIN
    SET NOCOUNT ON;

    -- (117) THE WAREHOUSE CHOSEN, AND THE WAREHOUSES UNDER IT (a parent is a group, not a place). Empty: no warehouse filter.
    DECLARE @Wh TABLE (Id INT NOT NULL PRIMARY KEY);
    IF @WarehouseId IS NOT NULL
        INSERT INTO @Wh (Id) SELECT s.Id FROM masterdata.fn_Warehouse_Subtree(@WarehouseId) s;
    IF @Today IS NULL SET @Today = CAST(SYSUTCDATETIME() AS DATE);
    DECLARE @SlowDays INT = 90;

    /* 1 ---------------------------------------------------------------------------- top items */
    SELECT TOP (10) i.Id AS ItemId, i.ItemCode, i.ItemName,
           Pieces          = SUM(x.Sign * l.QuantityBase),
           SalesBase       = CONVERT(DECIMAL(18,2), SUM(x.Sign * l.NetSalesBase)),
           GrossProfitBase = CONVERT(DECIMAL(18,2), SUM(x.Sign * l.GrossProfitBase))
    FROM sales.SalesDocumentLines l
    INNER JOIN sales.SalesDocuments d ON d.Id = l.DocumentId
    INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
    CROSS APPLY (SELECT Sign = CASE t.Code WHEN N'SINV' THEN 1 WHEN N'SRET' THEN -1 ELSE 0 END) x
    INNER JOIN inventory.Items i ON i.Id = l.ItemId
    WHERE d.Status = 2 AND x.Sign <> 0 AND d.DocumentDate BETWEEN @From AND @To
      AND (@BranchId IS NULL OR d.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR l.WarehouseId IN (SELECT Id FROM @Wh))
    GROUP BY i.Id, i.ItemCode, i.ItemName
    HAVING SUM(x.Sign * l.NetSalesBase) > 0
    ORDER BY SUM(x.Sign * l.NetSalesBase) DESC, i.ItemCode;

    /* 2 ---------------------------------------------------------------------------- top customers */
    WITH bought AS (
        SELECT TOP (10) d.ClientId,
               SalesBase    = SUM(x.Sign * d.TotalAmountBase),
               InvoiceCount = SUM(CASE WHEN x.Sign = 1 THEN 1 ELSE 0 END)
        FROM sales.SalesDocuments d
        INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
        CROSS APPLY (SELECT Sign = CASE t.Code WHEN N'SINV' THEN 1 WHEN N'SRET' THEN -1 ELSE 0 END) x
        WHERE d.Status = 2 AND x.Sign <> 0 AND d.DocumentDate BETWEEN @From AND @To
          AND (@BranchId IS NULL OR d.BranchId = @BranchId)
          AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))
        GROUP BY d.ClientId
        HAVING SUM(x.Sign * d.TotalAmountBase) > 0
        ORDER BY SUM(x.Sign * d.TotalAmountBase) DESC
    )
    SELECT b.ClientId, ClientName = p.PartyName,
           SalesBase = CONVERT(DECIMAL(18,2), b.SalesBase), b.InvoiceCount,
           OutstandingBase = CONVERT(DECIMAL(18,2), ISNULL(o.OutstandingBase, 0))
    FROM bought b
    INNER JOIN masterdata.Parties p ON p.Id = b.ClientId
    OUTER APPLY (SELECT OutstandingBase = SUM(s.OutstandingAmount / NULLIF(d.ExchangeRate, 0))
                 FROM sales.SalesDocuments d
                 INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code = N'SINV'
                 CROSS APPLY sales.fn_InvoiceSettlement(d.Id) s
                 WHERE d.ClientId = b.ClientId AND d.Status = 2 AND s.OutstandingAmount > 0.005
                   AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                   AND (@WarehouseId IS NULL OR EXISTS (SELECT 1 FROM sales.SalesDocumentLines wl INNER JOIN @Wh wh ON wh.Id = wl.WarehouseId WHERE wl.DocumentId = d.Id))) o
    ORDER BY b.SalesBase DESC, p.PartyName;

    /* 3 ---------------------------------------------------------------------------- sales by branch (every branch) */
    SELECT b.Id AS BranchId, b.BranchName,
           SalesBase       = CONVERT(DECIMAL(18,2), ISNULL(SUM(x.Sign * d.TotalAmountBase), 0)),
           GrossProfitBase = CONVERT(DECIMAL(18,2), ISNULL(SUM(x.Sign * d.TotalGrossProfitBase), 0)),
           InvoiceCount    = ISNULL(SUM(CASE WHEN x.Sign = 1 THEN 1 END), 0)
    FROM sales.SalesDocuments d
    INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId
    CROSS APPLY (SELECT Sign = CASE t.Code WHEN N'SINV' THEN 1 WHEN N'SRET' THEN -1 ELSE 0 END) x
    INNER JOIN masterdata.Branches b ON b.Id = d.BranchId
    WHERE d.Status = 2 AND x.Sign <> 0 AND d.DocumentDate BETWEEN @From AND @To
    GROUP BY b.Id, b.BranchName
    ORDER BY ISNULL(SUM(x.Sign * d.TotalAmountBase), 0) DESC, b.BranchName;

    /* 4 ---------------------------------------------------------------------------- cash / bank accounts */
    DECLARE @Cash TABLE (AccountId INT NULL, InBase DECIMAL(18,2) NOT NULL, InCount INT NOT NULL,
                         OutBase DECIMAL(18,2) NOT NULL, OutCount INT NOT NULL);
    INSERT INTO @Cash (AccountId, InBase, InCount, OutBase, OutCount)
    SELECT m.AccountId, SUM(m.InBase), SUM(m.InCount), SUM(m.OutBase), SUM(m.OutCount)
    FROM (
        SELECT AccountId = l.CashBankAccountId, InBase = l.AmountBase, InCount = 1, OutBase = CAST(0 AS DECIMAL(18,2)), OutCount = 0
        FROM sales.ReceiptLines l
        INNER JOIN sales.Receipts r ON r.Id = l.ReceiptId
        WHERE r.Status = 2 AND r.ReceiptDate BETWEEN @From AND @To
          AND (@BranchId IS NULL OR r.BranchId = @BranchId)
        UNION ALL
        SELECT l.CashBankAccountId, 0, 0, l.AmountBase, 1
        FROM purchase.PaymentLines l
        INNER JOIN purchase.Payments p ON p.Id = l.PaymentId
        WHERE p.Status = 2 AND p.PaymentDate BETWEEN @From AND @To
          AND (@BranchId IS NULL OR p.BranchId = @BranchId)
    ) m
    GROUP BY m.AccountId;

    SELECT x.AccountId, x.AccountCode, x.AccountName, x.AccountType, x.CurrencyCode, x.InBase, x.InCount, x.OutBase, x.OutCount
    FROM (
        SELECT AccountId = a.Id, a.AccountCode, a.AccountName, a.AccountType, CurrencyCode = cu.CurrencyCode,
               InBase = ISNULL(c.InBase, 0), InCount = ISNULL(c.InCount, 0),
               OutBase = ISNULL(c.OutBase, 0), OutCount = ISNULL(c.OutCount, 0)
        FROM masterdata.CashBankAccounts a
        LEFT JOIN masterdata.Currencies cu ON cu.Id = a.CurrencyId
        LEFT JOIN @Cash c ON c.AccountId = a.Id
        WHERE a.IsActive = 1 OR c.AccountId IS NOT NULL
        UNION ALL
        SELECT NULL, NULL, N'No account', NULL, NULL, c.InBase, c.InCount, c.OutBase, c.OutCount
        FROM @Cash c
        WHERE c.AccountId IS NULL
    ) x
    ORDER BY CASE WHEN x.AccountId IS NULL THEN 1 ELSE 0 END, x.AccountName;

    /* 5 and 6 ---------------------------------------------------------------------- transfers on the way */
    DECLARE @Way TABLE (PostingId INT NOT NULL PRIMARY KEY, Pieces INT NOT NULL);
    INSERT INTO @Way (PostingId, Pieces)
    SELECT p.Id, SUM(pl.QuantityBase - pl.SettledBase)
    FROM inventory.TransferPostings p
    INNER JOIN inventory.TransferPostingLines pl ON pl.PostingId = p.Id AND pl.QuantityBase > pl.SettledBase
    INNER JOIN masterdata.Warehouses wf ON wf.Id = p.FromWarehouseId
    INNER JOIN masterdata.Warehouses wt ON wt.Id = p.ToWarehouseId
    WHERE p.Kind = N'Dispatch' AND p.Status = 2
      AND (@BranchId IS NULL OR wf.BranchId = @BranchId OR wt.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR p.FromWarehouseId IN (SELECT Id FROM @Wh) OR p.ToWarehouseId IN (SELECT Id FROM @Wh))
    GROUP BY p.Id;

    SELECT Dispatches = COUNT(*),
           Pieces     = ISNULL(SUM(w.Pieces), 0),
           Late       = ISNULL(SUM(CASE WHEN p.Eta < @Today THEN 1 END), 0)
    FROM @Way w
    INNER JOIN inventory.TransferPostings p ON p.Id = w.PostingId;

    SELECT TOP (10) PostingId = p.Id, p.TransferOrderId, DispatchNumber = p.DocumentNumber, OrderNumber = o.DocumentNumber,
           FromWarehouse = wf.WarehouseCode, ToWarehouse = wt.WarehouseCode,
           p.PostingDate, p.Eta, w.Pieces,
           IsLate = CAST(CASE WHEN p.Eta < @Today THEN 1 ELSE 0 END AS BIT)
    FROM @Way w
    INNER JOIN inventory.TransferPostings p ON p.Id = w.PostingId
    INNER JOIN inventory.TransferOrders o ON o.Id = p.TransferOrderId
    INNER JOIN masterdata.Warehouses wf ON wf.Id = p.FromWarehouseId
    INNER JOIN masterdata.Warehouses wt ON wt.Id = p.ToWarehouseId
    ORDER BY p.Eta, p.Id;

    /* 7 and 8 ---------------------------------------------------------------------- slow-moving stock */
    DECLARE @Since DATE = DATEADD(DAY, -@SlowDays, @Today);
    DECLARE @Slow TABLE (ItemId INT NOT NULL PRIMARY KEY, OnHand INT NOT NULL, ValueBase DECIMAL(18,2) NOT NULL, LastSale DATE NULL);
    INSERT INTO @Slow (ItemId, OnHand, ValueBase, LastSale)
    SELECT s.ItemId, s.OnHand, CONVERT(DECIMAL(18,2), s.OnHand * ISNULL(i.AverageCost, 0)), ls.LastSale
    FROM (SELECT m.ItemId, OnHand = SUM(m.QuantityBase),
                 FirstIn = MIN(CASE WHEN m.QuantityBase > 0 THEN CAST(m.MovementDate AS DATE) END)
          FROM inventory.StockMovements m
          INNER JOIN masterdata.Warehouses w ON w.Id = m.WarehouseId
          WHERE w.IsTransit = 0 AND (@BranchId IS NULL OR w.BranchId = @BranchId)
                                AND (@WarehouseId IS NULL OR m.WarehouseId IN (SELECT Id FROM @Wh))
          GROUP BY m.ItemId) s
    INNER JOIN inventory.Items i ON i.Id = s.ItemId
    OUTER APPLY (SELECT LastSale = MAX(d.DocumentDate)
                 FROM sales.SalesDocumentLines l
                 INNER JOIN sales.SalesDocuments d ON d.Id = l.DocumentId AND d.Status = 2
                 INNER JOIN inventory.DocumentTypes t ON t.Id = d.DocumentTypeId AND t.Code = N'SINV'
                 WHERE l.ItemId = s.ItemId
                   AND (@BranchId IS NULL OR d.BranchId = @BranchId)
                   AND (@WarehouseId IS NULL OR l.WarehouseId IN (SELECT Id FROM @Wh))) ls
    WHERE s.OnHand > 0 AND i.IsActive = 1
      AND i.IsBivac = 0                                         -- (124)
      AND s.FirstIn <= @Since                                   -- in stock long enough to have sold
      AND (ls.LastSale IS NULL OR ls.LastSale < @Since);

    SELECT Items = COUNT(*), Pieces = ISNULL(SUM(s.OnHand), 0), ValueBase = ISNULL(SUM(s.ValueBase), 0), SlowDays = @SlowDays
    FROM @Slow s;

    WITH ranked AS (
        SELECT s.ItemId, i.ItemCode, i.ItemName, s.OnHand, s.ValueBase, s.LastSale,
               ByValue  = ROW_NUMBER() OVER (ORDER BY s.ValueBase DESC, i.ItemCode),
               ByPieces = ROW_NUMBER() OVER (ORDER BY s.OnHand DESC, i.ItemCode)
        FROM @Slow s
        INNER JOIN inventory.Items i ON i.Id = s.ItemId
    )
    SELECT r.ItemId, r.ItemCode, r.ItemName, r.OnHand, r.ValueBase, LastSaleDate = r.LastSale, r.ByValue, r.ByPieces
    FROM ranked r
    WHERE r.ByValue <= 10 OR r.ByPieces <= 10
    ORDER BY r.ByValue;

    /* 9, 10 and 11 ----------------------------------------------------------------- container charges missing */
    DECLARE @Received TABLE (ContainerId INT NOT NULL PRIMARY KEY, Posted INT NOT NULL, Drafts INT NOT NULL);
    INSERT INTO @Received (ContainerId, Posted, Drafts)
    SELECT c.Id,
           (SELECT COUNT(*) FROM logistics.ContainerCharges ch WHERE ch.ContainerId = c.Id AND ch.Status = 2),
           (SELECT COUNT(*) FROM logistics.ContainerCharges ch WHERE ch.ContainerId = c.Id AND ch.Status = 1)
    FROM logistics.Containers c
    WHERE c.Status IN (6, 7) AND c.OffloadedDate BETWEEN @From AND @To
      AND (@BranchId IS NULL OR c.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR c.WarehouseId IN (SELECT Id FROM @Wh));

    SELECT ReceivedContainers = COUNT(*),
           WithoutCharge      = ISNULL(SUM(CASE WHEN r.Posted = 0 THEN 1 END), 0),
           DraftOnly          = ISNULL(SUM(CASE WHEN r.Posted = 0 AND r.Drafts > 0 THEN 1 END), 0)
    FROM @Received r;

    WITH perContainer AS (   -- each received container and charge type once: posted, or in draft only
        SELECT ch.ContainerId, ch.ChargeTypeId, IsPosted = MAX(CASE WHEN ch.Status = 2 THEN 1 ELSE 0 END)
        FROM logistics.ContainerCharges ch
        INNER JOIN @Received r ON r.ContainerId = ch.ContainerId
        WHERE ch.Status IN (1, 2)
        GROUP BY ch.ContainerId, ch.ChargeTypeId
    )
    SELECT TOP (8) ct.Id AS ChargeTypeId, ct.ChargeName,
           EnteredContainers = SUM(pc.IsPosted),
           DraftContainers   = SUM(1 - pc.IsPosted),
           MissingContainers = (SELECT COUNT(*) FROM @Received) - COUNT(*)
    FROM perContainer pc
    INNER JOIN purchase.ChargeTypes ct ON ct.Id = pc.ChargeTypeId AND ct.IsDeduction = 0
    GROUP BY ct.Id, ct.ChargeName
    ORDER BY COUNT(*) DESC, ct.ChargeName;

    SELECT TOP (10) c.Id AS ContainerId, c.ContainerRef, c.ContainerNo, c.OffloadedDate, DraftCharges = r.Drafts
    FROM @Received r
    INNER JOIN logistics.Containers c ON c.Id = r.ContainerId
    WHERE r.Posted = 0
    ORDER BY c.OffloadedDate, c.Id;

    /* 12 --------------------------------------------------------------------------- lead time per supplier */
    DECLARE @LtFrom DATE = DATEADD(DAY, 1, DATEADD(MONTH, -12, @To));
    SELECT SupplierId = po.SupplierId, SupplierName = p.PartyName,
           Days     = CONVERT(DECIMAL(9,1), SUM(CAST(DATEDIFF(DAY, po.DocumentDate, g.DocumentDate) AS DECIMAL(18,2)) * l.QuantityBase) / SUM(l.QuantityBase)),
           Pieces   = SUM(l.QuantityBase),
           Receipts = COUNT(DISTINCT g.Id)
    FROM purchase.GoodsReceiptLines l
    INNER JOIN purchase.GoodsReceipts g          ON g.Id = l.GoodsReceiptId AND g.Status = 2
    INNER JOIN purchase.PurchaseDocumentLines pl ON pl.Id = l.PoLineId
    INNER JOIN purchase.PurchaseDocuments po     ON po.Id = pl.DocumentId
    INNER JOIN masterdata.Parties p              ON p.Id = po.SupplierId
    WHERE l.QuantityBase > 0
      AND g.DocumentDate BETWEEN @LtFrom AND @To
      AND po.DocumentDate <= g.DocumentDate
      AND (@BranchId IS NULL OR g.BranchId = @BranchId)
      AND (@WarehouseId IS NULL OR ISNULL(l.WarehouseId, g.WarehouseId) IN (SELECT Id FROM @Wh))
    GROUP BY po.SupplierId, p.PartyName
    ORDER BY SUM(l.QuantityBase) DESC, p.PartyName;
END
GO

/* ================================================================== 10. The Item Balance report: a BIVAC item at the cost of its own rows */

-- Re-created (124) from the body of script 114: + IsBivac on the items and ByRowCost on the events. Nothing else changes.

CREATE OR ALTER PROCEDURE reporting.usp_ItemBalance_Data
    @UserId       INT,
    @WarehouseIds NVARCHAR(MAX) = NULL,    -- comma separated; a parent takes every warehouse under it; NULL / empty = all the user's
    @ItemIds      NVARCHAR(MAX) = NULL,    -- comma separated
    @FamilyIds    NVARCHAR(MAX) = NULL,    -- comma separated; a family takes its sub-families. Items and families: either
    @DateFrom     DATE,
    @DateTo       DATE,
    @Detail       BIT = 0                  -- 1: the events carry their document (the drill-down)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Start DATETIME2(3) = CAST(@DateFrom AS DATETIME2(3));
    DECLARE @End   DATETIME2(3) = DATEADD(DAY, 1, CAST(@DateTo AS DATETIME2(3)));   -- Date To inclusive

    /* -- The warehouses: the user's, the chosen ones (and everything under them) among them ------------------------ */
    DECLARE @Refusal NVARCHAR(400) = security.fn_User_WarehouseRefusal(@UserId, NULLIF(LTRIM(RTRIM(@WarehouseIds)), N''));
    IF @Refusal IS NOT NULL THROW 50010, @Refusal, 1;

    CREATE TABLE #Usable (WarehouseId INT NOT NULL PRIMARY KEY);
    IF security.fn_User_IsUnrestricted(@UserId) = 1
        INSERT INTO #Usable (WarehouseId) SELECT Id FROM masterdata.Warehouses;
    ELSE
        INSERT INTO #Usable (WarehouseId)
        SELECT u.WarehouseId FROM security.fn_User_Warehouses(@UserId) u
        INNER JOIN masterdata.Warehouses w ON w.Id = u.WarehouseId
        WHERE w.IsTransit = 0;

    CREATE TABLE #Wh (WarehouseId INT NOT NULL PRIMARY KEY);
    IF NULLIF(LTRIM(RTRIM(@WarehouseIds)), N'') IS NULL
        INSERT INTO #Wh (WarehouseId) SELECT WarehouseId FROM #Usable;
    ELSE
        INSERT INTO #Wh (WarehouseId)
        SELECT DISTINCT s.Id
        FROM (SELECT DISTINCT Id = TRY_CAST(LTRIM(RTRIM(value)) AS INT) FROM STRING_SPLIT(@WarehouseIds, N',')) p
        CROSS APPLY masterdata.fn_Warehouse_Subtree(p.Id) s
        INNER JOIN #Usable u ON u.WarehouseId = s.Id
        WHERE p.Id IS NOT NULL;

    /* -- The items: the chosen ones and those of the chosen families (and their sub-families); none = every item --- */
    DECLARE @AllItems BIT = CASE WHEN NULLIF(LTRIM(RTRIM(@ItemIds)), N'') IS NULL AND NULLIF(LTRIM(RTRIM(@FamilyIds)), N'') IS NULL THEN 1 ELSE 0 END;
    CREATE TABLE #Chosen (ItemId INT NOT NULL PRIMARY KEY);
    IF @AllItems = 0
    BEGIN
        WITH fam AS
        (
            SELECT f.Id FROM masterdata.ItemFamilies f
            WHERE f.Id IN (SELECT TRY_CAST(LTRIM(RTRIM(value)) AS INT) FROM STRING_SPLIT(ISNULL(@FamilyIds, N''), N','))
            UNION ALL
            SELECT c.Id FROM masterdata.ItemFamilies c INNER JOIN fam ON c.ParentId = fam.Id
        )
        INSERT INTO #Chosen (ItemId)
        SELECT i.Id FROM inventory.Items i
        WHERE i.Id IN (SELECT TRY_CAST(LTRIM(RTRIM(value)) AS INT) FROM STRING_SPLIT(ISNULL(@ItemIds, N''), N','))
           OR i.ItemFamilyId IN (SELECT Id FROM fam);
    END

    /* -- The documents left out: cancelled or reversed (their posting and its reversal), as usp_Item_RebuildCosts -- */
    CREATE TABLE #Undone (DocumentFamily NVARCHAR(20) COLLATE DATABASE_DEFAULT NOT NULL, DocumentTypeCode NVARCHAR(20) COLLATE DATABASE_DEFAULT NOT NULL, DocumentId INT NOT NULL,
                          DocumentNumber NVARCHAR(30) COLLATE DATABASE_DEFAULT NOT NULL);
    INSERT INTO #Undone (DocumentFamily, DocumentTypeCode, DocumentId, DocumentNumber)
    SELECT DISTINCT r.DocumentFamily, r.DocumentTypeCode, r.DocumentId, r.DocumentNumber
    FROM inventory.StockMovements r
    WHERE r.IsReversal = 1 AND r.MovementDate < @End;
    CREATE INDEX IX_Undone ON #Undone (DocumentFamily, DocumentTypeCode, DocumentId);

    /* -- The items of the report: a movement (or a cost adjustment) in one of the warehouses before Date To ends --- */
    CREATE TABLE #Scope (ItemId INT NOT NULL PRIMARY KEY);
    INSERT INTO #Scope (ItemId)
    SELECT DISTINCT m.ItemId
    FROM inventory.StockMovements m
    INNER JOIN #Wh w ON w.WarehouseId = m.WarehouseId
    WHERE m.MovementDate < @End
      AND (@AllItems = 1 OR EXISTS (SELECT 1 FROM #Chosen c WHERE c.ItemId = m.ItemId));
    INSERT INTO #Scope (ItemId)
    SELECT DISTINCT a.ItemId
    FROM inventory.CostAdjustments a
    INNER JOIN #Wh w ON w.WarehouseId = a.WarehouseId
    WHERE a.Kind = N'Inventory' AND a.AdjustmentDate < @End
      AND (@AllItems = 1 OR EXISTS (SELECT 1 FROM #Chosen c WHERE c.ItemId = a.ItemId))
      AND NOT EXISTS (SELECT 1 FROM #Scope s WHERE s.ItemId = a.ItemId);

    /* -- 1) the items --------------------------------------------------------------------------------------------- */
    SELECT i.Id AS ItemId, i.ItemCode, i.ItemName,
           Unit = (SELECT TOP (1) ut.UnitTypeName FROM inventory.ItemUnits u
                   INNER JOIN masterdata.UnitTypes ut ON ut.Id = u.UnitTypeId
                   WHERE u.ItemId = i.Id AND u.IsBaseUnit = 1 ORDER BY u.Id),
           f.FamilyName,
           i.IsBivac                                                       -- (124)
    FROM #Scope s
    INNER JOIN inventory.Items i            ON i.Id = s.ItemId
    LEFT  JOIN masterdata.ItemFamilies f    ON f.Id = i.ItemFamilyId;

    /* -- 2) the warehouses, each with the warehouse at the top of its tree ---------------------------------------- */
    WITH up AS
    (
        SELECT w.WarehouseId, AncestorId = w.WarehouseId, Depth = 0
        FROM #Wh w
        UNION ALL
        SELECT up.WarehouseId, p.ParentId, up.Depth + 1
        FROM up
        INNER JOIN masterdata.Warehouses p ON p.Id = up.AncestorId
        WHERE p.ParentId IS NOT NULL AND up.Depth < 20
    ),
    root AS
    (
        SELECT WarehouseId, AncestorId, Rn = ROW_NUMBER() OVER (PARTITION BY WarehouseId ORDER BY Depth DESC) FROM up
    )
    SELECT w.Id AS WarehouseId, w.WarehouseCode, w.WarehouseName, w.IsTransit, b.BranchCode,
           RootId = r.Id, RootCode = r.WarehouseCode, RootName = r.WarehouseName
    FROM root x
    INNER JOIN masterdata.Warehouses w ON w.Id = x.WarehouseId
    INNER JOIN masterdata.Warehouses r ON r.Id = x.AncestorId
    INNER JOIN masterdata.Branches b   ON b.Id = w.BranchId
    WHERE x.Rn = 1;

    /* -- 3) the events, in the replay's order (usp_Item_RebuildCosts: the date, movements before adjustments, id) -- */
    -- (124) A BIVAC ITEM IS NOT AT THE AVERAGE: each of its rows is worth what it says (first in first out wrote the cost
    --       of the pieces taken on every out, and of the pieces moved on a transfer). ByRowCost tells the replay.
    SELECT e.ItemId, e.WarehouseId, e.EventDate, e.Qty, e.Cost, e.Amount, e.GroupCode, e.ByRowCost,
           InScope  = CAST(CASE WHEN EXISTS (SELECT 1 FROM #Wh w WHERE w.WarehouseId = e.WarehouseId) THEN 1 ELSE 0 END AS BIT),
           InPeriod = CAST(CASE WHEN e.EventAt >= @Start THEN 1 ELSE 0 END AS BIT),
           -- the drill-down only
           EventAt          = CASE WHEN @Detail = 1 THEN e.EventAt END,
           DocumentTypeCode = CASE WHEN @Detail = 1 THEN e.DocumentTypeCode END,
           DocumentId       = CASE WHEN @Detail = 1 THEN e.DocumentId END,
           DocumentNumber   = CASE WHEN @Detail = 1 THEN e.DocumentNumber END,
           TransferOrderId  = CASE WHEN @Detail = 1 AND e.DocumentFamily = N'Transfer'
                                   THEN (SELECT tp.TransferOrderId FROM inventory.TransferPostings tp WHERE tp.Id = e.DocumentId) END
    FROM
    (
        SELECT m.ItemId, m.WarehouseId, EventAt = m.MovementDate, EventDate = CAST(m.MovementDate AS DATE), Src = 1, SrcId = m.Id,
               Qty = m.QuantityBase,
               -- (90) A TRANSFER MOVES NO COST: its incoming legs enter at the running average (NULL here).
               Cost = CASE WHEN m.DocumentFamily = N'Transfer' AND m.QuantityBase > 0 AND bi.IsBivac = 0 THEN NULL ELSE m.UnitCostBase END,
               Amount = CAST(NULL AS DECIMAL(18,2)),
               ByRowCost = bi.IsBivac,
               -- A container offload (CNT) or a local invoice (PINV) received goods before goods receipts: a purchase receipt.
               GroupCode = CASE WHEN m.DocumentTypeCode IN (N'CNT', N'PINV') AND m.QuantityBase > 0 THEN N'GRN+'
                                WHEN m.ReasonCode = N'TRF_LOSS' THEN N'TRF_LOSS'
                                WHEN m.DocumentFamily = N'Transfer' THEN CASE WHEN m.QuantityBase > 0 THEN N'TRF+' ELSE N'TRF-' END
                                ELSE m.DocumentTypeCode + CASE WHEN m.QuantityBase > 0 THEN N'+' ELSE N'-' END END,
               m.DocumentFamily, m.DocumentTypeCode, m.DocumentId, m.DocumentNumber
        FROM inventory.StockMovements m
        INNER JOIN #Scope s ON s.ItemId = m.ItemId
        INNER JOIN inventory.Items bi ON bi.Id = m.ItemId
        WHERE m.MovementDate < @End
          AND NOT EXISTS (SELECT 1 FROM #Undone r WHERE r.DocumentFamily = m.DocumentFamily AND r.DocumentTypeCode = m.DocumentTypeCode
                                                    AND r.DocumentId = m.DocumentId
                                                    AND (m.DocumentTypeCode <> N'CNT' OR r.DocumentNumber = m.DocumentNumber))
        UNION ALL
        SELECT a.ItemId, a.WarehouseId, a.AdjustmentDate, CAST(a.AdjustmentDate AS DATE), 2, CAST(a.Id AS INT), 0, NULL, a.AmountBase,
               CAST(0 AS BIT),
               N'ADJ', N'CostAdjustment', a.SourceKind, a.SourceId, a.SourceNumber
        FROM inventory.CostAdjustments a
        INNER JOIN #Scope s ON s.ItemId = a.ItemId
        WHERE a.Kind = N'Inventory' AND a.AdjustmentDate < @End
    ) e
    ORDER BY e.ItemId, e.EventAt, e.Src, e.SrcId;

    /* -- 4) the ledger's quantity on Date To, every row counted (the integrity check) ----------------------------- */
    SELECT m.ItemId, m.WarehouseId, QuantityBase = SUM(CAST(m.QuantityBase AS BIGINT))
    FROM inventory.StockMovements m
    INNER JOIN #Scope s ON s.ItemId = m.ItemId
    INNER JOIN #Wh w    ON w.WarehouseId = m.WarehouseId
    WHERE m.MovementDate < @End
    GROUP BY m.ItemId, m.WarehouseId;
END
GO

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
CREATE OR ALTER PROCEDURE reporting.usp_StockValuation_Data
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

/* ================================================================== 12. Once: the pieces of the BIVAC items that exist, from their stock history */

-- Every item ticked BIVAC Item before this script gets its pieces from its whole history (usp_Fifo_Rebuild): the ledger
-- rows that took its pieces out now say what those pieces cost, and its average is that of the pieces left. Once per
-- database; an item ticked later is worked out when it is ticked (usp_Item_Update).
IF NOT EXISTS (SELECT 1 FROM inventory.OneTimeSteps WHERE StepCode = N'124.FifoLayers')
BEGIN
    DECLARE @Item INT, @Done INT = 0;
    BEGIN TRY
        BEGIN TRANSACTION;
        DECLARE bivacs CURSOR LOCAL STATIC READ_ONLY FORWARD_ONLY FOR
            SELECT i.Id FROM inventory.Items i
            WHERE i.IsBivac = 1 AND EXISTS (SELECT 1 FROM inventory.StockMovements m WHERE m.ItemId = i.Id)
            ORDER BY i.Id;
        OPEN bivacs;
        FETCH NEXT FROM bivacs INTO @Item;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC inventory.usp_Fifo_Rebuild @Item;
            SET @Done += 1;
            FETCH NEXT FROM bivacs INTO @Item;
        END
        CLOSE bivacs; DEALLOCATE bivacs;
        INSERT INTO inventory.OneTimeSteps (StepCode, DoneAtUtc, Progress, Details)
        VALUES (N'124.FifoLayers', SYSUTCDATETIME(), @Done, N'BIVAC items: their pieces worked out once from their stock history (first in first out).');
        COMMIT TRANSACTION;
        PRINT 'BIVAC items worked out first in first out, once: ' + CAST(@Done AS NVARCHAR(10));
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

-- The warehouse access of script 92 is said first, before a piece is counted (script 92 re-creates its trigger at every
-- start, which forgets the order: set again here).
EXEC sp_settriggerorder @triggername = N'inventory.TR_StockMovements_WarehouseAccess', @order = N'First', @stmttype = N'INSERT';
GO

/* ================================================================== 13. Check */

-- The BIVAC items: the pieces their layers hold against the ledger's stock (expected equal wherever the stock is not
-- below zero), and the value of the pieces left against the sum of the ledger rows (expected equal to the cent).
SELECT i.ItemCode, w.WarehouseCode,
       OnHand = s.OnHand, InLayers = ISNULL(l.Qty, 0),
       LayerValue = CAST(ISNULL(l.Value, 0) AS DECIMAL(18,2)), LedgerValue = CAST(s.LedgerValue AS DECIMAL(18,2)),
       Ok = CASE WHEN ISNULL(l.Qty, 0) = CASE WHEN s.OnHand > 0 THEN s.OnHand ELSE 0 END THEN N'ok' ELSE N'CHECK' END
FROM (SELECT m.ItemId, m.WarehouseId, OnHand = SUM(m.QuantityBase), LedgerValue = SUM(m.QuantityBase * ISNULL(m.UnitCostBase, 0))
      FROM inventory.StockMovements m INNER JOIN inventory.Items i ON i.Id = m.ItemId AND i.IsBivac = 1
      GROUP BY m.ItemId, m.WarehouseId) s
INNER JOIN inventory.Items i       ON i.Id = s.ItemId
INNER JOIN masterdata.Warehouses w ON w.Id = s.WarehouseId
LEFT JOIN (SELECT ItemId, WarehouseId, Qty = SUM(QtyRemaining), Value = SUM(QtyRemaining * UnitCostBase) FROM inventory.FifoLayers GROUP BY ItemId, WarehouseId) l
       ON l.ItemId = s.ItemId AND l.WarehouseId = s.WarehouseId
ORDER BY i.ItemCode, w.WarehouseCode;

SELECT ChargeCode, ChargeName, IsBivac FROM purchase.ChargeTypes WHERE IsBivac = 1 ORDER BY ChargeCode;

PRINT 'Script 124 applied: BIVAC items leave first in first out, a BIVAC charge is a ticked charge type, Stock Valuation to a date.';
GO

SET NOEXEC OFF;
GO
