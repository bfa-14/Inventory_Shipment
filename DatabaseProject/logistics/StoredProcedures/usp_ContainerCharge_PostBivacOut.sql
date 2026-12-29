-- transaction, BEFORE the charge is divided over the container's items: 1 piece of the charge's BIVAC item leaves the
-- charge's warehouse (the one named on it, else the container's), first in first out, with the BIVAC Out's own procedures.
-- The charge keeps what the piece really cost (BivacFifoCostBase); an amount nobody typed BECOMES that cost, a typed one
-- stays and is the BIVAC Out's typed cost too.
CREATE   PROCEDURE logistics.usp_ContainerCharge_PostBivacOut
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

