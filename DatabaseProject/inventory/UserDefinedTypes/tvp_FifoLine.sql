CREATE TYPE [inventory].[tvp_FifoLine] AS TABLE (
    [LineNumber]   INT NOT NULL,
    [ItemId]       INT NOT NULL,
    [WarehouseId]  INT NOT NULL,
    [QuantityBase] INT NOT NULL,
    PRIMARY KEY CLUSTERED ([LineNumber] ASC));


GO

