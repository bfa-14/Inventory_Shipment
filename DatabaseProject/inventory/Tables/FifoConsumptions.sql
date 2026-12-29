CREATE TABLE [inventory].[FifoConsumptions] (
    [Id]           INT             IDENTITY (1, 1) NOT NULL,
    [LayerId]      INT             NULL,
    [MovementId]   BIGINT          NOT NULL,
    [ItemId]       INT             NOT NULL,
    [WarehouseId]  INT             NOT NULL,
    [Qty]          INT             NOT NULL,
    [UnitCostBase] DECIMAL (18, 6) NOT NULL,
    CONSTRAINT [PK_FifoConsumptions] PRIMARY KEY CLUSTERED ([Id] ASC),
    CONSTRAINT [CK_FifoConsumptions_Qty] CHECK ([Qty]>(0)),
    CONSTRAINT [FK_FifoConsumptions_Item] FOREIGN KEY ([ItemId]) REFERENCES [inventory].[Items] ([Id]),
    CONSTRAINT [FK_FifoConsumptions_Layer] FOREIGN KEY ([LayerId]) REFERENCES [inventory].[FifoLayers] ([Id]),
    CONSTRAINT [FK_FifoConsumptions_Warehouse] FOREIGN KEY ([WarehouseId]) REFERENCES [masterdata].[Warehouses] ([Id])
);


GO

CREATE NONCLUSTERED INDEX [IX_FifoConsumptions_ItemWarehouse]
    ON [inventory].[FifoConsumptions]([ItemId] ASC, [WarehouseId] ASC, [LayerId] ASC);


GO

CREATE NONCLUSTERED INDEX [IX_FifoConsumptions_Layer]
    ON [inventory].[FifoConsumptions]([LayerId] ASC);


GO

CREATE NONCLUSTERED INDEX [IX_FifoConsumptions_Movement]
    ON [inventory].[FifoConsumptions]([MovementId] ASC)
    INCLUDE([LayerId], [Qty], [UnitCostBase]);


GO

