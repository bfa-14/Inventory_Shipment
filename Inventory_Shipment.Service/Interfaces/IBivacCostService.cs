using Inventory_Shipment.Model.Common;
using Inventory_Shipment.Model.DTOs.Logistics;

namespace Inventory_Shipment.Service.Interfaces;

/// <summary>(97, 124) The BIVAC items a BIVAC charge may name and, once one is chosen, the piece each container would take.</summary>
public interface IBivacCostService
{
    Task<Result<BivacChargeOptionsDto>> GetChargeOptionsAsync(
        BivacChargeOptionsRequest request, CancellationToken cancellationToken = default);
}
