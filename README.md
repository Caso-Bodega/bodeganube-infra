# bodeganube-infra

Infraestructura y despliegue del caso **BodegaNube** (JVY0101): Docker Compose para correr todo el sistema en
un PC, el clúster **Docker Swarm** en AWS (EC2) y las pruebas de extremo a extremo.

## Repositorios del sistema

| Repositorio | Qué contiene |
|---|---|
| [ms-autenticacion](https://github.com/Caso-Bodega/ms-autenticacion) | Usuarios, login y emisión de JWT |
| [ms-gateway](https://github.com/Caso-Bodega/ms-gateway) | Spring Cloud Gateway: JWT, roles y API key del webhook |
| [ms-ordenes](https://github.com/Caso-Bodega/ms-ordenes) | Órdenes, idempotencia y reserva de stock |
| [ms-inventario](https://github.com/Caso-Bodega/ms-inventario) | Catálogo y stock |
| [ms-picking-despacho](https://github.com/Caso-Bodega/ms-picking-despacho) | Picking, despacho y tracking |
| [bodeganube-serverless](https://github.com/Caso-Bodega/bodeganube-serverless) | Amazon API Gateway, cola SQS y funciones Lambda |
| **bodeganube-infra** (este) | Docker Compose, Docker Swarm, EC2 y pruebas E2E |
| [doc](https://github.com/Caso-Bodega/doc) | Documentación del equipo y uso de IA |

## Estructura
```
bodeganube-infra
├── docker-compose.yml          todo el sistema en local (construye las imagenes desde cada repositorio)
├── docker-compose.swarm.yml    el mismo sistema para Docker Swarm: replicas, secretos, red overlay
├── postgres/01-crear-bases.sql una base de datos por microservicio (Database per Service)
├── swarm/scripts/              iniciar el manager, unir nodos, crear secretos, desplegar, escalar, estado
├── cloudformation/swarm-ec2.yaml   las 3 instancias EC2 del cluster (infraestructura como codigo)
├── .github/workflows/infra.yml     pipeline: validar, provisionar EC2, armar el cluster y desplegar el stack
├── .github/workflows/operar-cluster.yml   manual: estado, escalar, logs o e2e del cluster desde GitHub
├── pruebas/                    e2e.ps1 (flujo completo) y carga.ps1 (pico de ventas)
└── scripts/actualizar-credenciales-aws.ps1   copia las credenciales del Learner Lab a los secretos de GitHub
```

## 1. Todo el sistema en local con Docker Compose
Requisitos: Docker Desktop y los repositorios clonados uno al lado del otro en la misma carpeta (el
`docker-compose.yml` construye cada imagen desde `../ms-<servicio>`).

```powershell
cd bodeganube-infra
docker compose up -d --build     # construye las 5 imagenes e inicia 6 contenedores
docker compose ps                # todos deben quedar "healthy" (unos 30 segundos)
docker compose logs -f ms-ordenes
docker compose down              # detiene todo; con -v borra tambien la base de datos
```

| Contenedor | Puerto en tu PC | Para probar |
|---|---|---|
| ms-gateway | 8080 | `postman/ms-gateway.postman_collection.json` (flujo completo con JWT) |
| ms-autenticacion | 8081 | su colección de Postman |
| ms-ordenes | 8082 | su colección (necesita ms-inventario arriba) |
| ms-inventario | 8083 | su colección |
| ms-picking-despacho | 8084 | su colección |
| postgres | no se publica | crea las 4 bases con `postgres/01-crear-bases.sql` |

Usuarios de prueba: `operario` / `Operario.2026` y `tienda1` / `Tienda1.2026` (comercio `comercio-123`).
Si el puerto 8080 está ocupado en tu PC: `$env:GATEWAY_PUERTO=18080; docker compose up -d`.

## 2. Clúster Docker Swarm

### Arquitectura
```
                          Internet (Amazon API Gateway, GitHub Actions)
                                         │  :8080
          ┌──────────────────────────────┼──────────────────────────────┐
          │ routing mesh: el 8080 responde en cualquier nodo y Swarm lo │
          │ envia a una replica sana del gateway                        │
  ┌───────▼────────┐            ┌────────▼───────┐            ┌─────────▼──────┐
  │ manager-1      │            │ worker-1       │            │ worker-2       │
  │ (Leader)       │◄──2377────►│                │◄──7946────►│                │
  │ postgres       │            │ ms-gateway     │            │ ms-gateway     │
  │ ms-inventario  │            │ ms-ordenes     │            │ ms-ordenes     │
  │ ms-picking     │            │ ms-autentic.   │            │ ms-inventario  │
  └────────────────┘            └────────────────┘            └────────────────┘
          └──────────── red overlay "backend" (VXLAN 4789/udp) ────────────┘
```
Las réplicas se reparten solas entre los nodos (`placement.preferences: spread`). Solo el gateway publica un
puerto; los microservicios y PostgreSQL quedan en la red overlay interna.

### `docker-compose.swarm.yml`
Es un archivo Compose (formato 3.8) que `docker stack deploy` entiende. Cada servicio tiene:
- `image`: la imagen que publica su pipeline en GitHub Container Registry (`ghcr.io/caso-bodega/<servicio>`).
- `deploy.replicas`: cuántas copias corren (gateway 2, ordenes 2, inventario 2, autenticación 1, picking 1).
- `deploy.update_config`: actualización de a una réplica, levantando primero la nueva (`start-first`) y volviendo
  atrás sola si no queda healthy (`failure_action: rollback`).
- `deploy.restart_policy`: si una réplica se cae, Swarm la levanta de nuevo.
- `deploy.resources`: límites y reservas de CPU y memoria por réplica.
- `secrets`: contraseñas y claves como secretos de Swarm (cifrados), montados en `/run/secrets`.
- `networks: backend`: red overlay que une los contenedores de todos los nodos.

### Scripts (`swarm/scripts`)

| Script | Dónde se corre | Qué hace |
|---|---|---|
| `init-manager.sh <ip-privada>` | manager | `docker swarm init` y muestra los comandos para unir nodos |
| `unir-nodo.sh <worker\|manager> <token> <ip-manager>` | nodo nuevo | `docker swarm join` |
| `crear-secretos.sh` | manager | crea los 5 secretos del stack (los que falten) |
| `desplegar.sh` | manager | crea secretos, `docker stack deploy` y espera que todas las réplicas estén arriba |
| `escalar.sh <servicio> <n>` | manager | `docker service scale` y muestra en qué nodo quedó cada réplica |
| `estado.sh` | manager | nodos, servicios y réplicas por nodo |

Todos se pueden volver a correr sin romper nada (si el nodo ya está en el Swarm o el secreto ya existe, no lo
repiten).

### Armar el clúster a mano
El pipeline `infra.yml` hace todo esto solo; a mano son estos pasos (por SSH en cada instancia):
```bash
# 1. En el MANAGER (con el repositorio copiado en ~/bodeganube)
bash ~/bodeganube/swarm/scripts/init-manager.sh <IP_PRIVADA_DEL_MANAGER>
#    -> imprime: bash unir-nodo.sh worker <TOKEN> <IP_PRIVADA_DEL_MANAGER>

# 2. En cada WORKER
bash unir-nodo.sh worker <TOKEN> <IP_PRIVADA_DEL_MANAGER>

# 3. De vuelta en el MANAGER
cd ~/bodeganube && WEBHOOK_API_KEY=<clave> bash swarm/scripts/desplegar.sh
bash swarm/scripts/estado.sh
```

### Añadir un nodo worker
1. Crear la instancia (otra EC2 con Docker en el mismo grupo de seguridad, para que tenga abiertos 2377, 7946 y
   4789).
2. En el manager: `docker swarm join-token -q worker` (entrega el token).
3. En el nodo nuevo: `bash unir-nodo.sh worker <TOKEN> <IP_PRIVADA_DEL_MANAGER>`.
4. En el manager: `docker node ls` lo muestra `Ready`. Las réplicas nuevas (o las que se reprogramen) ya pueden
   correr ahí; para repartir las actuales: `docker service update --force bodeganube_ms-ordenes`.

### Añadir un nodo manager
Los managers mantienen el estado del clúster con Raft y necesitan mayoría: con 3 managers el clúster sigue
administrable aunque caiga uno. Se usa siempre un número impar (1, 3 o 5).
1. En un manager: `docker swarm join-token -q manager`.
2. En el nodo nuevo: `bash unir-nodo.sh manager <TOKEN> <IP_PRIVADA_DEL_MANAGER>`.
3. También se puede ascender un worker existente: `docker node promote bodeganube-worker-1`
   (y bajarlo con `docker node demote`).
4. Para sacar un nodo sin cortar servicios: `docker node update --availability drain <nodo>` (Swarm mueve sus
   réplicas a otros nodos) y después `docker swarm leave` en ese nodo.

### Escalar
```bash
bash swarm/scripts/escalar.sh ms-ordenes 4    # hacia arriba: 2 replicas nuevas, repartidas entre los nodos
bash swarm/scripts/escalar.sh ms-ordenes 2    # hacia abajo: Swarm detiene 2 replicas
```
El gateway llama a `http://ms-ordenes:8082`, una IP virtual que Swarm balancea entre todas las réplicas
sanas, así que las nuevas empiezan a recibir tráfico apenas quedan healthy, sin tocar la configuración.

**Desde GitHub, sin SSH local:** *Actions* → **Operar el cluster** → *Run workflow*, con la acción `estado`,
`escalar` (servicio y número de réplicas), `logs`, `e2e` o `carga` (50, 100 o 200 avisos en paralelo). Las tres primeras entran al manager con los secretos
`SWARM_HOST` y `SWARM_SSH_KEY` y corren `estado.sh`, `escalar.sh` o `docker service logs`; `e2e` corre
`pruebas/e2e.ps1` contra Amazon API Gateway con el secreto `WEBHOOK_TOKEN`. La salida queda en el resumen de la
ejecución, así que cualquier integrante opera y prueba el clúster sin tener la llave del laboratorio ni el token.

### Actualizar sin cortes
El pipeline de cada microservicio hace `docker service update --image ghcr.io/caso-bodega/<servicio>:sha-<commit>`.
Con `order: start-first` Swarm levanta la réplica nueva, espera su healthcheck, recién entonces baja la vieja y
pasa a la siguiente. En la prueba local se hicieron 90 peticiones durante la actualización de ms-inventario y
las 90 respondieron 200. Si la nueva versión no queda healthy en 60 s, Swarm vuelve sola a la anterior.

### Decisiones técnicas
| Decisión | Escalabilidad | Disponibilidad | Mantenibilidad |
|---|---|---|---|
| 3 nodos en instancias separadas (1 manager + 2 workers) | se suma capacidad agregando workers | si cae un worker, Swarm reprograma sus réplicas en los otros | todos los nodos se crean igual con CloudFormation |
| 2 réplicas en el camino crítico (gateway, ordenes, inventario) y 1 en el resto | se escala solo lo que recibe más carga | ninguna caída de una réplica corta la venta | réplicas declaradas en un solo archivo |
| `spread: node.id` | aprovecha la CPU y memoria de todos los nodos | las 2 réplicas de un servicio no quedan en el mismo nodo | Swarm decide la ubicación, no hay que fijarla a mano |
| Rolling update `start-first` + healthcheck + rollback | — | despliegues sin corte | una versión mala vuelve atrás sola |
| `restart_policy: any` | — | autorreparación de contenedores caídos | — |
| Límites y reservas de CPU/memoria | el scheduler ubica réplicas donde hay recursos | un servicio no ahoga a los demás | consumo predecible por réplica |
| Solo el gateway publica un puerto (routing mesh) | entra por cualquier nodo | si cae el nodo de una réplica, el 8080 sigue respondiendo en los otros | una sola puerta que proteger |
| Secretos de Swarm en vez de variables de entorno | — | — | las claves no quedan en el repositorio ni en `docker inspect` |
| Imágenes inmutables por commit (`sha-<commit>`) | — | se puede volver a cualquier versión | se sabe exactamente qué código corre |
| PostgreSQL fijado al manager con volumen | — | los datos sobreviven a reinicios | **limitación**: es un punto único; en producción se usaría Amazon RDS Multi-AZ |
| 1 solo manager | — | **limitación**: si cae, los servicios siguen corriendo pero no se puede administrar; para alta disponibilidad se agregan 2 managers (ver arriba) | — |

## 3. Provisionar el clúster en AWS (AWS Academy Learner Lab)

### Recursos (`cloudformation/swarm-ec2.yaml`)
- **Grupo de seguridad**: 22 (SSH) y 8080 (gateway) desde Internet; 2377/tcp, 7946/tcp-udp y 4789/udp solo
  entre los nodos del clúster.
- **3 instancias EC2** `t3.medium` con Amazon Linux 2023 y disco de 20 GB. Docker se instala al arrancar
  (`UserData`), con el nombre de host `bodeganube-manager-1`, `-worker-1` y `-worker-2`.
- **IP elástica** para el manager: no cambia aunque el Learner Lab apague y vuelva a encender las instancias.
- Llave SSH `vockey` (el archivo `labsuser.pem` del Learner Lab) y la VPC por defecto.

### Pipeline (`.github/workflows/infra.yml`)

| Etapa | Cuándo | Qué hace |
|---|---|---|
| 1. Validar | siempre (también en los PR) | `cfn-lint` a la plantilla, `docker stack config` al archivo del stack y ShellCheck a los scripts |
| 2. Provisionar EC2 | push a `main` o *Run workflow* | `aws cloudformation deploy` del stack `bodeganube-swarm` y obtiene las IP de los nodos |
| 3. Configurar el clúster | después de la 2 | espera que Docker esté instalado, copia los archivos al manager, `init-manager.sh`, une los workers con `unir-nodo.sh`, crea los secretos y corre `desplegar.sh`; al final verifica `http://<manager>:8080/actuator/health` |

El resumen de la ejecución muestra la IP del manager: ese es el valor del secreto `SWARM_HOST`.

### Secretos de la organización en GitHub

| Secreto | De dónde sale |
|---|---|
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | Learner Lab → *AWS Details* → *AWS CLI: Show*. **Caducan cada 4 horas**: `scripts/actualizar-credenciales-aws.ps1` los actualiza desde el portapapeles |
| `SWARM_SSH_KEY` | Learner Lab → *AWS Details* → *Download PEM* (contenido completo de `labsuser.pem`) |
| `SWARM_HOST` | IP pública del manager (resumen del pipeline `infra.yml`) |
| `WEBHOOK_API_KEY` | clave aleatoria compartida entre la Lambda procesadora y el gateway |

### Notas del Learner Lab
- Las instancias se apagan cuando termina la sesión del laboratorio y vuelven a encender con *Start Lab*. El
  clúster se recupera solo (Swarm guarda su estado y el manager mantiene su IP elástica).
- El rol `LabRole` y la llave `vockey` ya existen en la cuenta; la plantilla no crea roles IAM.

### Cuenta de AWS por integrante
Cada integrante despliega el sistema completo en **su propio** Learner Lab. Los pipelines que crean o actualizan
recursos tienen, en *Run workflow*, el campo **integrante** (`lucas`, `nicolas` o `brandon`), y con él eligen los
secretos de esa cuenta:

| Secreto | lucas (y los push a `main`) | nicolas | brandon |
|---|---|---|---|
| Credenciales del Learner Lab | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | los mismos con `_NICOLAS` | los mismos con `_BRANDON` |
| Llave `labsuser.pem` | `SWARM_SSH_KEY` | `SWARM_SSH_KEY_NICOLAS` | `SWARM_SSH_KEY_BRANDON` |
| IP del manager | `SWARM_HOST` | `SWARM_HOST_NICOLAS` | `SWARM_HOST_BRANDON` |

`WEBHOOK_API_KEY` y `WEBHOOK_TOKEN` son comunes. Orden para levantar todo en una cuenta nueva:

1. Learner Lab → *Start Lab*. *AWS Details* → *AWS CLI: Show* (copiar el bloque) y *Download PEM*.
2. `powershell -ExecutionPolicy Bypass -File .\scripts\actualizar-credenciales-aws.ps1 -Integrante nicolas -Llave $HOME\Downloads\labsuser.pem`
   (lee las credenciales del portapapeles; hace falta ser owner de la organización).
3. *Actions* → **Infraestructura Swarm** → *Run workflow* → integrante `nicolas` (unos 8 minutos). El resumen
   muestra la IP del manager.
4. `powershell -ExecutionPolicy Bypass -File .\scripts\actualizar-credenciales-aws.ps1 -Integrante nicolas -SwarmHost <IP> -SinCredenciales`
5. En bodeganube-serverless, *Run workflow* con integrante `nicolas` en **Cola SQS**, **Lambdas** y **API
   Gateway**, en ese orden y esperando que cada uno termine en verde antes de lanzar el siguiente (las Lambdas
   usan la cola y API Gateway usa la Lambda receptora). El resumen de API Gateway muestra la `ApiUrl`.
6. Los pipelines de los microservicios (*Run workflow* en `main`, integrante `nicolas`) despliegan la versión
   nueva en ese clúster, y **Operar el cluster** lo administra y lo prueba.

En cada sesión nueva del laboratorio solo se repiten el paso 1 y el 2 sin `-Llave` (las credenciales duran 4
horas). La IP del manager y la `ApiUrl` no cambian.

## 4. Pruebas de extremo a extremo y de carga
Scripts de PowerShell (Windows PowerShell 5.1 o PowerShell 7) en `pruebas/`:

```powershell
# En la nube: URL de Amazon API Gateway (salida ApiUrl del stack bodeganube-api) y el secreto WEBHOOK_TOKEN
.\pruebas\e2e.ps1   -ApiUrl https://<id>.execute-api.us-east-1.amazonaws.com -WebhookToken "<token>"
.\pruebas\carga.ps1 -ApiUrl https://<id>.execute-api.us-east-1.amazonaws.com -WebhookToken "<token>" -Cantidad 100

# En local (docker compose): el aviso va directo al gateway con la API key
.\pruebas\e2e.ps1 -ApiUrl http://localhost:8080
```

**`e2e.ps1`** recorre el flujo completo y marca OK/FALLA en cada paso: login del operario y del comercio →
creación de un producto → webhook (202 en menos de un segundo) → la orden aparece `LISTA_PARA_PICKING` después de
pasar por SQS y las dos Lambdas (mide cuánto tardó) → el stock queda reservado → el mismo aviso reenviado no
duplica la orden → picking, empaque, despacho con tracking y descuento de stock → el comercio solo ve sus órdenes,
sin JWT se responde 401 y un comercio no puede crear productos (403).

**`carga.ps1`** simula un pico de ventas: envía N avisos en paralelo, mide en cuánto tiempo quedan todas las
órdenes listas y comprueba que el stock reservado sea exactamente N (sin sobreventa). Para la demostración de
escalabilidad se corre mientras se escala ms-ordenes en el clúster:
```bash
bash swarm/scripts/escalar.sh ms-ordenes 4   # durante la carga
bash swarm/scripts/estado.sh                 # replicas repartidas entre los nodos
bash swarm/scripts/escalar.sh ms-ordenes 2   # al terminar
```
Esta prueba encontró un error real en ms-inventario: con 40 reservas simultáneas del mismo producto solo se
registraban 11. Se corrigió con un bloqueo de fila en la base de datos (ver README de ms-inventario).

## Ramas
`main` tiene la versión entregada, `develop` integra el trabajo en curso y cada cambio entra desde una rama
`feature/...` con un Pull Request hacia `develop`.
