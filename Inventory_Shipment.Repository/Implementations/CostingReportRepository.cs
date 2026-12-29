using System.Data;
using Dapper;
using Inventory_Shipment.Model.DTOs.Inventory;
using Inventory_Shipment.Model.DTOs.Sales;
using Inventory_Shipment.Repository.Database;
using Inventory_Shipment.Repository.Interfaces;

namespace Inventory_Shipment.Repository.Implementations;

public sealed class CostingReportRepository : ICostingReportRepository
{
    private readonly ISqlConnectionFactory _connectionFactory;

    public CostingReportRepository(ISqlConnectionFactory connectionFactory)
    {
        _connectionFactory = connectionFactory;
    }

    /// <summary>
    /// reporting.usp_StockValuation_Data (script 124): the pieces of each item (and warehouse), with what the service needs
    /// to price them - the stored average, the ledger's value (a BIVAC item's, first in first out), the last costs - and,
    /// for a date, the events it replays the average from.
    /// </summary>
    public async Task<(IReadOnlyList<InventoryValuationDataRow> Rows, IReadOnlyList<InventoryValuationEventRow> Events)> ValuationAsync(
        int? warehouseId, int? familyId, bool includeBivac, DateOnly? asOf, CancellationToken cancellationToken = default)
    {
        var parameters = new DynamicParameters();
        parameters.Add("WarehouseId", warehouseId, DbType.Int32);
        parameters.Add("FamilyId", familyId, DbType.Int32);
        parameters.Add("IncludeBivac", includeBivac, DbType.Boolean);
        parameters.Add("AsOf", asOf?.ToDateTime(TimeOnly.MinValue), DbType.Date);

        await using var connection = _connectionFactory.Create();
        await using var grid = await connection.QueryMultipleAsync(new CommandDefinition(
            "reporting.usp_StockValuation_Data", parameters,
            commandType: CommandType.StoredProcedure, commandTimeout: 120, cancellationToken: cancellationToken));

        var rows = (await grid.ReadAsync<InventoryValuationDataRow>()).AsList();
        var events = asOf is null || grid.IsConsumed
            ? []
            : (await grid.ReadAsync<InventoryValuationEventRow>()).AsList();
        return (rows, events);
    }

    public async Task<IReadOnlyList<SalesProfitRowDto>> SalesProfitAsync(
        SalesProfitQuery query, CancellationToken cancellationToken = default)
    {
        var parameters = new
        {
            DateFrom = query.DateFrom?.ToDateTime(TimeOnly.MinValue),
            DateTo = query.DateTo?.ToDateTime(TimeOnly.MinValue),
            query.BranchId,
            query.ClientId,
            query.SalesmanId,
            query.ItemFamilyId,
            query.BrandId,
            query.ItemId,
            GroupBy = SalesProfitGroupings.Normalize(query.GroupBy) ?? SalesProfitGroupings.Invoice,
        };

        await using var connection = _connectionFactory.Create();
        var rows = await connection.QueryAsync<SalesProfitRowDto>(new CommandDefinition(
            "sales.usp_SalesProfit_Report", parameters,
            commandType: CommandType.StoredProcedure, cancellationToken: cancellationToken));

        return rows.AsList();
    }
}
