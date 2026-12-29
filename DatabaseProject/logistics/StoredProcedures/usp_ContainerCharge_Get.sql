-- first out cost. Nothing else changes.

CREATE   PROCEDURE logistics.usp_ContainerCharge_Get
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

