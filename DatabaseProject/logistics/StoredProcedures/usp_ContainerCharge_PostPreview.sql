-- says before the click when no piece is left for it. Nothing else changes.

CREATE   PROCEDURE logistics.usp_ContainerCharge_PostPreview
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

