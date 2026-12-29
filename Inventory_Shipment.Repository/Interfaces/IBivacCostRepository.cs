using Inventory_Shipment.Model.DTOs.Logistics;

namespace Inventory_Shipment.Repository.Interfaces;

/// <summary>(97, 124) What a BIVAC charge on the chosen containers may name, and the piece each container would take.</summary>
public interface IBivacCostRepository
{
    Task<BivacChargeOptionsDto> GetChargeOptionsAsync(
        IReadOnlyCollection<(int ContainerId, int? WarehouseId)> containers, int? itemId, CancellationToken cancellationToken = default);
}
