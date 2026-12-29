/* ================================================================== 4. First in first out: keeping the pieces */

-- One BIVAC item is moved by one document at a time: whoever reads or writes its pieces holds this lock until the commit.
CREATE   PROCEDURE inventory.usp_Fifo_Lock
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

