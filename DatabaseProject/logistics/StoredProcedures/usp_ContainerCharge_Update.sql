-- BIVAC draft's warehouse and whether its amount is typed or first in first out. Nothing else changes.

CREATE   PROCEDURE logistics.usp_ContainerCharge_Update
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

