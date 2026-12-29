using System.Data;
using Dapper;
using Inventory_Shipment.Model.DTOs.Logistics;
using Inventory_Shipment.Repository.Database;
using Inventory_Shipment.Repository.Interfaces;

namespace Inventory_Shipment.Repository.Implementations;

public sealed class BivacCostRepository : IBivacCostRepository
{
    internal const string BivacTypeName = "logistics.tvp_ContainerBivac";

    private readonly ISqlConnectionFactory _connectionFactory;

    public BivacCostRepository(ISqlConnectionFactory connectionFactory)
    {
        _connectionFactory = connectionFactory;
    }

    /// <summary>
    /// logistics.usp_ContainerCharge_BivacOptions (124): the active BIVAC items, and - once an item is named - the piece
    /// each container would take, first in first out, from its warehouse.
    /// </summary>
    public async Task<BivacChargeOptionsDto> GetChargeOptionsAsync(
        IReadOnlyCollection<(int ContainerId, int? WarehouseId)> containers, int? itemId, CancellationToken cancellationToken = default)
    {
        var parameters = new DynamicParameters();
        parameters.Add("@Containers", ToBivacTable(containers.Select(c => (c.ContainerId, c.WarehouseId, (decimal?)null))).AsTableValuedParameter(BivacTypeName));
        parameters.Add("@ItemId", itemId, DbType.Int32);

        await using var connection = _connectionFactory.Create();
        using var grid = await connection.QueryMultipleAsync(new CommandDefinition(
            "logistics.usp_ContainerCharge_BivacOptions", parameters,
            commandType: CommandType.StoredProcedure, cancellationToken: cancellationToken));
        var items = (await grid.ReadAsync<BivacChargeOptionDto>()).AsList();
        var pieces = itemId is null || grid.IsConsumed ? [] : (await grid.ReadAsync<BivacContainerPieceDto>()).AsList();
        return new BivacChargeOptionsDto { Items = items, Containers = pieces };
    }

    /// <summary>The rows as logistics.tvp_ContainerBivac (ContainerId, WarehouseId, CostBase): the type's column order.</summary>
    internal static DataTable ToBivacTable(IEnumerable<(int ContainerId, int? WarehouseId, decimal? CostBase)> rows)
    {
        var table = new DataTable();
        table.Columns.Add("ContainerId", typeof(int));
        table.Columns.Add("WarehouseId", typeof(int));
        table.Columns.Add("CostBase", typeof(decimal));
        foreach (var row in rows)
        {
            table.Rows.Add(row.ContainerId, (object?)row.WarehouseId ?? DBNull.Value, (object?)row.CostBase ?? DBNull.Value);
        }

        return table;
    }
}
