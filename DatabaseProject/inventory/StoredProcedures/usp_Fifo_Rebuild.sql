-- the items that were BIVAC items before this script. The cancelled documents (their rows and their reversals) are left
-- out, as usp_Item_RebuildCosts; the rest in the order of the dates. The outs' ledger rows get the cost of their pieces.
CREATE   PROCEDURE inventory.usp_Fifo_Rebuild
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

