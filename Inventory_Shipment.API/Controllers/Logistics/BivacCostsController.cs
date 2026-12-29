using Inventory_Shipment.API.Authorization;
using Inventory_Shipment.API.Extensions;
using Inventory_Shipment.Model.DTOs.Logistics;
using Inventory_Shipment.Model.Security;
using Inventory_Shipment.Service.Interfaces;
using Microsoft.AspNetCore.Mvc;

namespace Inventory_Shipment.API.Controllers.Logistics;

/// <summary>
/// Scripts 97 and 124: the BIVAC items a charge on the chosen containers may name and, for the item chosen, the piece each
/// container would take out of its warehouse, first in first out. (The cost per port of script 97 is gone.)
/// </summary>
[ApiController]
[Produces("application/json")]
public sealed class BivacCostsController : ControllerBase
{
    private readonly IBivacCostService _service;

    public BivacCostsController(IBivacCostService service)
    {
        _service = service;
    }

    /// <summary>The BIVAC items a BIVAC charge on these containers may name; with an item, each container's piece and its cost.</summary>
    [HttpPost("api/logistics/container-charges/bivac-options")]
    [HasPermission(Permissions.Containers.ChargesCreate)]
    [ProducesResponseType<BivacChargeOptionsDto>(StatusCodes.Status200OK)]
    [ProducesResponseType<ProblemDetails>(StatusCodes.Status400BadRequest)]
    public async Task<ActionResult<BivacChargeOptionsDto>> GetChargeOptions(
        [FromBody] BivacChargeOptionsRequest request, CancellationToken cancellationToken)
        => (await _service.GetChargeOptionsAsync(request, cancellationToken)).ToActionResult(this);
}
