CREATE TYPE [logistics].[tvp_ContainerBivac] AS TABLE (
    [ContainerId] INT             NOT NULL,
    [WarehouseId] INT             NULL,
    [CostBase]    DECIMAL (18, 2) NULL,
    PRIMARY KEY CLUSTERED ([ContainerId] ASC));


GO

