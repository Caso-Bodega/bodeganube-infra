<#
.SYNOPSIS
  Prueba de carga: envia muchos avisos de venta al mismo tiempo y mide cuanto tarda el sistema en procesarlos.

.DESCRIPTION
  Simula un pico de ventas (por ejemplo un Cyber Day). Los avisos se envian en paralelo y despues se cuenta
  cuantas ordenes quedaron creadas y en cuanto tiempo. Sirve para mostrar en el video:
    - Que el webhook responde rapido aunque lleguen muchos avisos (la cola SQS absorbe el pico).
    - Que la cola se vacia a un ritmo controlado (MaximumConcurrency de la Lambda procesadora).
    - Que al escalar ms-ordenes en Docker Swarm el sistema sigue respondiendo sin errores:
        bash swarm/scripts/escalar.sh ms-ordenes 4

.EXAMPLE
  .\carga.ps1 -ApiUrl https://abc123.execute-api.us-east-1.amazonaws.com -WebhookToken "<token>" -Cantidad 100
#>
param(
    [Parameter(Mandatory = $true)][string]$ApiUrl,
    [string]$WebhookToken = "",
    [string]$ApiKey = "clave-local-solo-para-desarrollo",
    [string]$OperarioPassword = "Operario.2026",
    [int]$Cantidad = 50,
    [int]$EsperaMaximaSegundos = 300
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'comun.ps1')
Add-Type -AssemblyName System.Net.Http
$ApiUrl = $ApiUrl.TrimEnd('/')

$token = Get-Token -ApiUrl $ApiUrl -Usuario 'operario' -Clave $OperarioPassword
$operario = @{ Authorization = "Bearer $token" }
$sello = Get-Date -Format 'MMddHHmmss'
$sku = "CARGA-$sello"
$r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/productos" -Cabeceras $operario -Cuerpo @{ sku = $sku; nombre = 'Producto de carga'; stockDisponible = ($Cantidad * 2) }
Test-Paso "Crear producto $sku con stock suficiente" $r.Status 201

if ($WebhookToken) {
    $ruta = "$ApiUrl/api/v1/webhooks/ventas"; $cabecera = 'X-Webhook-Token'; $valor = $WebhookToken
} else {
    $ruta = "$ApiUrl/api/v1/webhooks/ordenes"; $cabecera = 'X-Api-Key'; $valor = $ApiKey
}

Write-Host "`nEnviando $Cantidad avisos en paralelo a $ruta ..." -ForegroundColor Cyan
$cliente = New-Object System.Net.Http.HttpClient
$cliente.Timeout = [TimeSpan]::FromSeconds(60)
$reloj = [Diagnostics.Stopwatch]::StartNew()
$tareas = @()
for ($i = 1; $i -le $Cantidad; $i++) {
    $json = @{ externalOrderId = "carga-$sello-$i"; comercioId = 'comercio-123'; items = @(@{ productoId = $sku; cantidad = 1 }) } | ConvertTo-Json -Depth 5 -Compress
    $peticion = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $ruta)
    $peticion.Headers.Add($cabecera, $valor)
    $peticion.Content = New-Object System.Net.Http.StringContent($json, [Text.Encoding]::UTF8, 'application/json')
    $tareas += $cliente.SendAsync($peticion)
}
[void][System.Threading.Tasks.Task]::WaitAll($tareas)
$envio = $reloj.Elapsed.TotalSeconds
$codigos = $tareas | ForEach-Object { [int]$_.Result.StatusCode } | Group-Object | ForEach-Object { "$($_.Name) x$($_.Count)" }
Write-Host ("Avisos enviados en {0:N1} s. Respuestas: {1}" -f $envio, ($codigos -join ', '))
$aceptados = @($tareas | Where-Object { [int]$_.Result.StatusCode -lt 300 }).Count
Test-Paso "Avisos aceptados por el webhook" $aceptados $Cantidad

Write-Host "`nEsperando que se procesen ..." -ForegroundColor Cyan
do {
    $listas = @(Get-OrdenesPorExternalId -ApiUrl $ApiUrl -Token $token -Prefijo "carga-$sello-" | Where-Object { $_.estado -eq 'LISTA_PARA_PICKING' }).Count
    Write-Host ("  {0,5:N1} s  ordenes listas: {1}/{2}" -f $reloj.Elapsed.TotalSeconds, $listas, $Cantidad)
    if ($listas -ge $Cantidad) { break }
    Start-Sleep -Seconds 3
} while ($reloj.Elapsed.TotalSeconds -lt $EsperaMaximaSegundos)
$total = $reloj.Elapsed.TotalSeconds
Test-Paso "Ordenes LISTA_PARA_PICKING" $listas $Cantidad
Write-Host ("`n{0} avisos procesados en {1:N1} s ({2:N1} ordenes por segundo)" -f $listas, $total, ($listas / [Math]::Max($total, 0.1))) -ForegroundColor Cyan

$r = Invoke-Api -Metodo GET -Url "$ApiUrl/api/v1/productos/$sku" -Cabeceras $operario
Test-Paso "Stock reservado = cantidad de ordenes" $r.Json.stockReservado $Cantidad

$fallas = Show-Resumen
exit $fallas
