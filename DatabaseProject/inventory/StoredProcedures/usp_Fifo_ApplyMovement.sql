-- rebuild (in the order of the dates), under usp_Fifo_Lock.
CREATE   PROCEDURE inventory.usp_Fifo_ApplyMovement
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

