CREATE TABLE [inventory].[FifoLayers] (
    [Id]           INT             IDENTITY (1, 1) NOT NULL,
    [ItemId]       INT             NOT NULL,
    [WarehouseId]  INT             NOT NULL,
    [MovementId]   BIGINT          NOT NULL,
    [LayerDate]    DATETIME2 (3)   NOT NULL,
    [QtyIn]        INT             NOT NULL,
    [QtyRemaining] INT             NOT NULL,
    [UnitCostBase] DECIMAL (18, 6) NOT NULL,
    CONSTRAINT [PK_FifoLayers] PRIMARY KEY CLUSTERED ([Id] ASC),
    CONSTRAINT [CK_FifoLayers_Qty] CHECK ([QtyIn]>(0) AND [QtyRemaining]>=(0) AND [QtyRemaining]<=[QtyIn]),
    CONSTRAINT [FK_FifoLayers_Item] FOREIGN KEY ([ItemId]) REFERENCES [inventory].[Items] ([Id]),
    CONSTRAINT [FK_FifoLayers_Warehouse] FOREIGN KEY ([WarehouseId]) REFERENCES [masterdata].[Warehouses] ([Id])
);


GO

CREATE NONCLUSTERED INDEX [IX_FifoLayers_ItemWarehouse]
    ON [inventory].[FifoLayers]([ItemId] ASC, [WarehouseId] ASC, [LayerDate] ASC, [Id] ASC)
    INCLUDE([QtyRemaining], [UnitCostBase]);


GO

CREATE NONCLUSTERED INDEX [IX_FifoLayers_Movement]
    ON [inventory].[FifoLayers]([MovementId] ASC);


GO

