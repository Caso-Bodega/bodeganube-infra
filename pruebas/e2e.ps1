<#
.SYNOPSIS
  Prueba de extremo a extremo de BodegaNube: desde el aviso de venta del canal externo hasta el despacho.

.DESCRIPTION
  Recorre el flujo completo y muestra OK/FALLA en cada paso:
    1. Login del operario y del comercio (JWT emitido por ms-autenticacion).
    2. El operario crea un producto con stock.
    3. Llega un aviso de venta (webhook). En la nube: Amazon API Gateway -> Lambda receptora -> SQS -> Lambda
       procesadora -> Spring Cloud Gateway -> ms-ordenes -> ms-inventario (reserva de stock).
    4. Se espera que la orden aparezca LISTA_PARA_PICKING y se mide cuanto tardo.
    5. Se reenvia el mismo aviso: no se duplica la orden (idempotencia).
    6. Picking y despacho con numero de seguimiento (ms-picking-despacho), y descuento del stock.
    7. El comercio ve solo sus ordenes; las rutas protegidas rechazan accesos sin permiso.

.EXAMPLE
  # Nube (URL de Amazon API Gateway y token del webhook, secreto WEBHOOK_TOKEN)
  .\e2e.ps1 -ApiUrl https://abc123.execute-api.us-east-1.amazonaws.com -WebhookToken "<token>"

.EXAMPLE
  # Local con docker compose (sin API Gateway ni Lambdas: el aviso va directo al gateway con la API key)
  .\e2e.ps1 -ApiUrl http://localhost:8080
#>
param(
    [Parameter(Mandatory = $true)][string]$ApiUrl,
    [string]$WebhookToken = "",
    [string]$ApiKey = "clave-local-solo-para-desarrollo",
    [string]$OperarioPassword = "Operario.2026",
    [string]$ComercioPassword = "Tienda1.2026",
    [int]$EsperaMaximaSegundos = 120
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'comun.ps1')
$ApiUrl = $ApiUrl.TrimEnd('/')
$modo = $(if ($WebhookToken) { 'NUBE (API Gateway + SQS + Lambda)' } else { 'LOCAL (gateway directo con API key)' })
Write-Host "Prueba E2E contra $ApiUrl - modo $modo" -ForegroundColor Cyan

Write-Host "`n1) Autenticacion" -ForegroundColor Cyan
$tokenOperario = Get-Token -ApiUrl $ApiUrl -Usuario 'operario' -Clave $OperarioPassword
$tokenComercio = Get-Token -ApiUrl $ApiUrl -Usuario 'tienda1' -Clave $ComercioPassword
$operario = @{ Authorization = "Bearer $tokenOperario" }
$comercio = @{ Authorization = "Bearer $tokenComercio" }

Write-Host "`n2) Catalogo" -ForegroundColor Cyan
$sello = Get-Date -Format 'MMddHHmmss'
$sku = "E2E-$sello"
$r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/productos" -Cabeceras $operario -Cuerpo @{ sku = $sku; nombre = 'Polera E2E'; stockDisponible = 10 }
Test-Paso "Crear producto $sku con stock 10" $r.Status 201

Write-Host "`n3) Aviso de venta (webhook)" -ForegroundColor Cyan
$externalId = "shopify-e2e-$sello"
$aviso = @{ externalOrderId = $externalId; comercioId = 'comercio-123'; items = @(@{ productoId = $sku; cantidad = 2 }) }
$r = Send-Aviso -ApiUrl $ApiUrl -Aviso $aviso -WebhookToken $WebhookToken -ApiKey $ApiKey
$esperado = $(if ($WebhookToken) { 202 } else { 201 })
Test-Paso "Webhook aceptado" $r.Status $esperado
Write-Host ("         respuesta en {0} ms" -f $r.Ms)

Write-Host "`n4) Procesamiento asincrono: la orden debe quedar LISTA_PARA_PICKING" -ForegroundColor Cyan
$reloj = [Diagnostics.Stopwatch]::StartNew()
$orden = $null
while ($reloj.Elapsed.TotalSeconds -lt $EsperaMaximaSegundos) {
    $orden = Get-OrdenesPorExternalId -ApiUrl $ApiUrl -Token $tokenOperario -Prefijo $externalId | Select-Object -First 1
    if ($orden -and $orden.estado -ne 'PENDIENTE_STOCK') { break }
    Start-Sleep -Seconds 2
}
Test-Paso "Orden creada desde el aviso" $(if ($orden) { 'si' } else { 'no' }) 'si'
Test-Paso "Estado de la orden" $orden.estado 'LISTA_PARA_PICKING'
Write-Host ("         de webhook a orden lista: {0:N1} s" -f $reloj.Elapsed.TotalSeconds)
$r = Invoke-Api -Metodo GET -Url "$ApiUrl/api/v1/productos/$sku" -Cabeceras $operario
Test-Paso "Stock reservado en ms-inventario" $r.Json.stockReservado 2

Write-Host "`n5) Idempotencia: el canal reenvia el mismo aviso" -ForegroundColor Cyan
$r = Send-Aviso -ApiUrl $ApiUrl -Aviso $aviso -WebhookToken $WebhookToken -ApiKey $ApiKey
$esperado = $(if ($WebhookToken) { 202 } else { 200 })
Test-Paso "Reenvio aceptado" $r.Status $esperado
if ($WebhookToken) { Start-Sleep -Seconds 10 }
$cantidad = @(Get-OrdenesPorExternalId -ApiUrl $ApiUrl -Token $tokenOperario -Prefijo $externalId).Count
Test-Paso "Sigue habiendo una sola orden" $cantidad 1

Write-Host "`n6) Picking y despacho" -ForegroundColor Cyan
$id = $orden.id
$r = Invoke-Api -Metodo PATCH -Url "$ApiUrl/api/v1/ordenes/$id/estado" -Cabeceras $operario -Cuerpo @{ estado = 'EN_PICKING' }
Test-Paso "Orden pasa a EN_PICKING" $r.Json.estado 'EN_PICKING'
$r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/picking" -Cabeceras $operario -Cuerpo @{ ordenId = $id; transportista = 'Starken' }
Test-Paso "Abrir picking" $r.Status 201
$r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/picking/$id/confirmar-empaque" -Cabeceras $operario
Test-Paso "Confirmar empaque" $r.Status 200
$r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/picking/$id/despachar" -Cabeceras $operario
Test-Paso "Despachar" $r.Status 200
Write-Host ("         numero de seguimiento: {0}" -f $r.Json.trackingNumber)
$r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/productos/$sku/descontar" -Cabeceras $operario -Cuerpo @{ cantidad = 2 }
Test-Paso "Descontar el stock despachado" $r.Status 200
$r = Invoke-Api -Metodo PATCH -Url "$ApiUrl/api/v1/ordenes/$id/estado" -Cabeceras $operario -Cuerpo @{ estado = 'DESPACHADA' }
Test-Paso "Orden pasa a DESPACHADA" $r.Json.estado 'DESPACHADA'

Write-Host "`n7) Seguridad y Tenant Isolation" -ForegroundColor Cyan
$r = Invoke-Api -Metodo GET -Url "$ApiUrl/api/v1/ordenes?comercioId=otro-comercio" -Cabeceras $comercio
$comercios = (@($r.Json) | ForEach-Object { $_.comercioId } | Sort-Object -Unique) -join ','
Test-Paso "El comercio solo ve sus ordenes" $comercios 'comercio-123'
$r = Invoke-Api -Metodo GET -Url "$ApiUrl/api/v1/productos"
Test-Paso "Sin JWT la API responde 401" $r.Status 401
$r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/productos" -Cabeceras $comercio -Cuerpo @{ sku = 'X'; nombre = 'X'; stockDisponible = 1 }
Test-Paso "Un COMERCIO no puede crear productos (403)" $r.Status 403
if ($WebhookToken) {
    $r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/webhooks/ventas" -Cuerpo $aviso
    Test-Paso "Webhook sin token rechazado (401)" $r.Status 401
}

$fallas = Show-Resumen
exit $fallas
