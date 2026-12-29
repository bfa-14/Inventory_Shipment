using Inventory_Shipment.Model.Common;
using Inventory_Shipment.Model.DTOs.Logistics;
using Inventory_Shipment.Repository.Interfaces;
using Inventory_Shipment.Service.Interfaces;

namespace Inventory_Shipment.Service.Implementations;

/// <summary>
/// (97, 124) What a BIVAC charge is typed from: the active BIVAC items and, for the item chosen, the piece each container
/// would take out of its warehouse, first in first out. The cost per port of script 97 is gone (script 124): a BIVAC costs
/// what its piece cost when it came in.
/// </summary>
public sealed class BivacCostService : IBivacCostService
{
    private const int MaxContainers = 5000;
    private readonly IBivacCostRepository _repository;

    public BivacCostService(IBivacCostRepository repository)
    {
        _repository = repository;
    }

    public async Task<Result<BivacChargeOptionsDto>> GetChargeOptionsAsync(
        BivacChargeOptionsRequest request, CancellationToken cancellationToken = default)
    {
        // A container named in Containers carries its warehouse; one named only in ContainerIds takes its own.
        var containers = new Dictionary<int, int?>();
        foreach (var id in request.ContainerIds ?? [])
        {
            if (id > 0)
            {
                containers.TryAdd(id, null);
            }
        }

        foreach (var container in request.Containers ?? [])
        {
            if (container is { ContainerId: > 0 })
            {
                containers[container.ContainerId] = container.WarehouseId is > 0 ? container.WarehouseId : null;
            }
        }

        if (containers.Count == 0)
        {
            return Result<BivacChargeOptionsDto>.Failure(ErrorType.Validation, "Choose the containers first.", "VALIDATION");
        }

        if (containers.Count > MaxContainers)
        {
            return Result<BivacChargeOptionsDto>.Failure(
                ErrorType.Validation, $"A BIVAC charge takes at most {MaxContainers:N0} containers.", "VALIDATION");
        }

        return Result<BivacChargeOptionsDto>.Success(await _repository.GetChargeOptionsAsync(
            containers.Select(c => (c.Key, c.Value)).ToList(), request.ItemId is > 0 ? request.ItemId : null, cancellationToken));
    }
}
