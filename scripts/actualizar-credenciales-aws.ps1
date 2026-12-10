<#
.SYNOPSIS
  Copia las credenciales del AWS Academy Learner Lab a los secretos de la organizacion en GitHub.

.DESCRIPTION
  Las credenciales del Learner Lab caducan cada 4 horas. Antes de correr un pipeline que use AWS:
    1. En el Learner Lab: Start Lab -> AWS Details -> AWS CLI: Show -> copiar TODO el bloque
       ([default] aws_access_key_id=... aws_secret_access_key=... aws_session_token=...).
    2. Ejecutar este script: lee el portapapeles y actualiza AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY y
       AWS_SESSION_TOKEN en la organizacion con la CLI de GitHub (gh). Requiere "gh auth login" como owner.

  Cuenta por integrante: con -Integrante nicolas (o brandon) los secretos se guardan con el sufijo _NICOLAS
  (AWS_ACCESS_KEY_ID_NICOLAS, ...), que son los que usan los pipelines al elegir ese integrante en Run workflow.
  La primera vez tambien se guarda la llave del laboratorio (-Llave, el labsuser.pem de "Download PEM") y,
  despues del pipeline "Infraestructura Swarm", la IP del manager (-SwarmHost).

.EXAMPLE
  .\scripts\actualizar-credenciales-aws.ps1

.EXAMPLE
  # Nicolas, la primera vez: credenciales (del portapapeles) y la llave de SU Learner Lab
  .\scripts\actualizar-credenciales-aws.ps1 -Integrante nicolas -Llave $HOME\Downloads\labsuser.pem

.EXAMPLE
  # Despues del pipeline de infraestructura: la IP del manager de su cluster (solo eso, sin tocar las credenciales)
  .\scripts\actualizar-credenciales-aws.ps1 -Integrante nicolas -SwarmHost 3.88.10.20 -SinCredenciales
#>
param(
    [string]$Organizacion = "Caso-Bodega",
    [ValidateSet("lucas", "nicolas", "brandon")][string]$Integrante = "lucas",
    [string]$Llave = "",
    [string]$SwarmHost = "",
    [switch]$SinCredenciales
)
$ErrorActionPreference = 'Stop'

# lucas usa los secretos de siempre; los demas, los mismos nombres con su sufijo
$sufijo = if ($Integrante -eq 'lucas') { '' } else { '_' + $Integrante.ToUpper() }
$secretos = [ordered]@{}

if (-not $SinCredenciales) {
    $texto = Get-Clipboard -Raw
    if (-not $texto) { throw "El portapapeles esta vacio: copia el bloque 'AWS CLI' del Learner Lab." }

    $valores = @{}
    foreach ($linea in ($texto -split "`r?`n")) {
        if ($linea -match '^\s*(aws_access_key_id|aws_secret_access_key|aws_session_token)\s*=\s*(\S+)\s*$') {
            $valores[$Matches[1]] = $Matches[2]
        }
    }
    foreach ($clave in 'aws_access_key_id', 'aws_secret_access_key', 'aws_session_token') {
        if (-not $valores.ContainsKey($clave)) { throw "No encontre $clave en el portapapeles." }
    }
    $secretos["AWS_ACCESS_KEY_ID$sufijo"] = $valores['aws_access_key_id']
    $secretos["AWS_SECRET_ACCESS_KEY$sufijo"] = $valores['aws_secret_access_key']
    $secretos["AWS_SESSION_TOKEN$sufijo"] = $valores['aws_session_token']
}

if ($Llave) {
    if (-not (Test-Path $Llave)) { throw "No existe el archivo $Llave (Learner Lab -> AWS Details -> Download PEM)." }
    # Fin de linea LF: ssh en Linux rechaza una llave con CRLF
    $pem = (Get-Content -Raw $Llave) -replace "`r`n", "`n"
    if ($pem -notmatch 'BEGIN RSA PRIVATE KEY|BEGIN PRIVATE KEY') { throw "$Llave no parece una llave privada (.pem)." }
    $secretos["SWARM_SSH_KEY$sufijo"] = $pem
}

if ($SwarmHost) {
    if ($SwarmHost -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw "SwarmHost debe ser una IP, por ejemplo 3.88.10.20" }
    $secretos["SWARM_HOST$sufijo"] = $SwarmHost
}

if ($secretos.Count -eq 0) { throw "No hay nada que actualizar." }

foreach ($nombre in $secretos.Keys) {
    $secretos[$nombre] | gh secret set $nombre --org $Organizacion --visibility all
    if ($LASTEXITCODE -ne 0) { throw "No se pudo actualizar $nombre (hace falta ser owner de la organizacion $Organizacion)" }
    Write-Host "Actualizado $nombre" -ForegroundColor Green
}
if (-not $SinCredenciales) {
    Write-Host "Listo. Las credenciales sirven por 4 horas; despues hay que repetir." -ForegroundColor Cyan
}
