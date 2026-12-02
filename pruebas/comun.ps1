# Funciones comunes de las pruebas (las cargan e2e.ps1 y carga.ps1). Compatible con PowerShell 5.1 y 7.

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$script:Resultados = New-Object System.Collections.ArrayList

# PowerShell 7.4+ corta cualquier respuesta https que traiga un encabezado Location http, aunque sea un 201.
# Contra API Gateway (https) el 201 de "crear producto" trae la URL interna del microservicio (http://...),
# asi que se desactiva esa revision. No sigue ninguna redireccion: el 201 no lo es. En 5.1 el parametro no existe.
$script:PermitirLocationHttp = (Get-Command Invoke-WebRequest).Parameters.ContainsKey('AllowInsecureRedirect')

# Llama a la API y devuelve Status, Json (respuesta ya convertida) y Ms (tiempo de respuesta).
# No lanza error con 4xx/5xx: esos codigos tambien se revisan en las pruebas.
function Invoke-Api {
    param(
        [string]$Metodo,
        [string]$Url,
        $Cuerpo = $null,
        [hashtable]$Cabeceras = @{}
    )
    $parametros = @{ Uri = $Url; Method = $Metodo; Headers = $Cabeceras; UseBasicParsing = $true; ContentType = 'application/json' }
    if ($null -ne $Cuerpo) { $parametros.Body = ($Cuerpo | ConvertTo-Json -Depth 6 -Compress) }
    if ($script:PermitirLocationHttp) { $parametros.AllowInsecureRedirect = $true }
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-WebRequest @parametros
        $status = [int]$r.StatusCode
        $contenido = $r.Content
    } catch {
        $respuesta = $_.Exception.Response
        if ($null -eq $respuesta) { throw }
        $status = [int]$respuesta.StatusCode
        $contenido = $_.ErrorDetails.Message
        if (-not $contenido -and $respuesta -is [System.Net.HttpWebResponse]) {
            $lector = New-Object IO.StreamReader($respuesta.GetResponseStream())
            $contenido = $lector.ReadToEnd()
        }
    }
    $reloj.Stop()
    $json = $null
    if ($contenido) { try { $json = ConvertFrom-Json -InputObject $contenido } catch { $json = $null } }
    return [pscustomobject]@{ Status = $status; Json = $json; Ms = $reloj.ElapsedMilliseconds }
}

# Registra una comprobacion y la muestra en verde (OK) o rojo (FALLA).
function Test-Paso {
    param([string]$Descripcion, $Obtenido, $Esperado)
    $ok = ("$Obtenido" -eq "$Esperado")
    [void]$script:Resultados.Add([pscustomobject]@{ Paso = $Descripcion; Esperado = "$Esperado"; Obtenido = "$Obtenido"; Resultado = $(if ($ok) { 'OK' } else { 'FALLA' }) })
    if ($ok) {
        Write-Host ("  OK     {0} ({1})" -f $Descripcion, $Obtenido) -ForegroundColor Green
    } else {
        Write-Host ("  FALLA  {0}: esperado {1}, obtenido {2}" -f $Descripcion, $Esperado, $Obtenido) -ForegroundColor Red
    }
}

function Show-Resumen {
    $fallas = @($script:Resultados | Where-Object { $_.Resultado -eq 'FALLA' }).Count
    $total = $script:Resultados.Count
    Write-Host ""
    if ($fallas -eq 0) {
        Write-Host "RESULTADO: $total de $total comprobaciones OK" -ForegroundColor Green
    } else {
        Write-Host "RESULTADO: $fallas de $total comprobaciones fallaron" -ForegroundColor Red
        $script:Resultados | Where-Object { $_.Resultado -eq 'FALLA' } | Format-Table -AutoSize | Out-Host
    }
    return $fallas
}

function Get-Token {
    param([string]$ApiUrl, [string]$Usuario, [string]$Clave)
    $r = Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/auth/login" -Cuerpo @{ username = $Usuario; password = $Clave }
    Test-Paso "Login de $Usuario" $r.Status 200
    if ($r.Status -ne 200) { throw "No se pudo iniciar sesion como $Usuario" }
    return $r.Json.token
}

# Envia un aviso de venta como lo haria el canal externo (Shopify).
# Nube: Amazon API Gateway -> Lambda receptora -> SQS (responde 202).
# Local: directo al gateway por la ruta M2M con API key (responde 201/200 de forma sincrona).
function Send-Aviso {
    param([string]$ApiUrl, [hashtable]$Aviso, [string]$WebhookToken, [string]$ApiKey)
    if ($WebhookToken) {
        return Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/webhooks/ventas" -Cuerpo $Aviso -Cabeceras @{ 'X-Webhook-Token' = $WebhookToken }
    }
    return Invoke-Api -Metodo POST -Url "$ApiUrl/api/v1/webhooks/ordenes" -Cuerpo $Aviso -Cabeceras @{ 'X-Api-Key' = $ApiKey }
}

function Get-OrdenesPorExternalId {
    param([string]$ApiUrl, [string]$Token, [string]$Prefijo)
    $r = Invoke-Api -Metodo GET -Url "$ApiUrl/api/v1/ordenes" -Cabeceras @{ Authorization = "Bearer $Token" }
    return @(@($r.Json) | Where-Object { $_.externalOrderId -like "$Prefijo*" })
}
