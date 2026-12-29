/* ================================================================== 5. Inventory In / Out / BIVAC Out: save, post, read */

-- Re-created (124) from the body of script 94: + a BIVAC item's out line is costed first in first out, and on a BIVAC Out a
-- cost sent with the line is typed and kept. Only the INSERT of the lines changes (and the two lines before it that read
-- the document type); every other statement is script 94's word for word.

CREATE   PROCEDURE inventory.usp_StockDocument_Save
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

