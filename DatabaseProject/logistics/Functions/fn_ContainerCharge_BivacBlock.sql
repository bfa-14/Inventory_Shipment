/* ================================================================== 8. A BIVAC charge: its type by the tick, its cost first in first out, its warehouse */

-- Re-created (124) from the body of script 97: the BIVAC charge type is the one TICKED "BIVAC charge" (it was the code BIV),
-- and no cost per port is asked for: the cost is that of the oldest piece of the warehouse it is taken from.
-- @ContainerIds stays in the signature, unread.
CREATE   FUNCTION logistics.fn_ContainerCharge_BivacBlock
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

