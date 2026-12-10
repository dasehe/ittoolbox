# ITToolBox v4.40.1 - Documentacion de producto y manual de usuario

**Idioma:** [English](Documentation.md) · Español (España)

> Version documentada: **4.40.1** (script `ITToolBox.ps1` en GitHub `dasehe/ittoolbox`; el proyecto no admite mas versiones por tamano). Este documento se actualiza en cada version nueva.

---

## 1. Brochure

**ITToolBox** es una caja de herramientas para administradores de sistemas **Windows**, en **un unico archivo `.ps1`**, sin instalacion ni dependencias propias. Gestiona el software de uno o varios PCs, lo sincroniza desde un catalogo compartido y se puede controlar **en lenguaje natural** con una IA local (sin enviar datos a la nube).

**Por que ITToolBox**
- **Un solo archivo autocontenido:** apps, packs, scripts y dispositivos Wake on LAN viven dentro del propio script; copiarlo es copiar toda la configuracion.
- **Instalacion desatendida:** winget, MS Store, instaladores .exe / .msi / .msix y scripts remotos, con requisitos previos encadenados.
- **Catalogo compartido:** un `AppsDB.json` publicado (URL, Nextcloud, Google Drive, OneDrive, Dropbox, GitHub, carpeta local o servidor HTTP propio) mantiene todos los equipos iguales, con vista previa antes de aplicar.
- **Administracion de flota (desde 4.15.0):** historial auditable de cada instalacion, informe de inventario, tareas programadas y despliegue remoto por WinRM.
- **Siempre sabes que esta haciendo (desde 4.14.13):** barra de progreso o indicador de espera con tiempo transcurrido en el arranque, instalaciones, actualizaciones, consultas a winget, descargas, escaneos de red y respuestas de la IA, en consola y en la interfaz web.
- **Cada app explica que hace (desde 4.14.12):** descripcion de una linea visible en consola, interfaz web y Modo IA.
- **Interfaz web integrada (desde 4.14.0):** `.\ITToolBox.ps1 -UI` abre en el navegador una interfaz moderna, responsiva y configurable (tema claro / oscuro, color de acento, densidad, ingles / espanol) con **todo el programa**. Va dentro del propio script y no necesita instalar nada (.NET HttpListener). Se genera sola a partir del estado del programa: apps, packs, scripts, acciones de IA y menus clasicos nuevos aparecen sin tocar la interfaz.
- **Sin Python (desde 4.14.0):** el servidor HTTP local es nativo (PowerShell + HttpListener), asi que funciona en equipos recien instalados.
- **IA local:** controla toda la aplicacion hablando (Ollama, LM Studio o cualquier servidor compatible OpenAI, en el PC o en la LAN). La IA solo puede ejecutar acciones registradas, nunca comandos libres. Tolera errores de escritura: si un nombre no esta en el catalogo propone las coincidencias mas cercanas y la busqueda en Winget / MS Store.
- **NetAgent:** agente de red en lenguaje natural (ping, descubrimiento, nmap, Wi-Fi, DNS, traceroute...).
- **Seguridad por diseno:** todo codigo remoto se muestra y se aprueba, certificados fijados por huella SHA-256, claves de API cifradas con DPAPI, el script nunca se reescribe si no parsea.
- **Bilingue:** ingles (el unico idioma integrado del programa) y espanol (Espana) como **paquete de idioma que se descarga de Git al elegirlo**; otros idiomas con traduccion por IA.

**Para quien:** administradores de sistemas, equipos de soporte TI, laboratorios y cualquiera que prepare o mantenga muchos PCs Windows.

---

## 2. Requisitos

| Requisito | Detalle |
|---|---|
| Sistema operativo | Windows 10 / 11 (solo Windows desde 4.14.3) |
| Interprete | Windows PowerShell **5.1** o PowerShell **7+** |
| Permisos | **Administrador** (`#Requires -RunAsAdministrator`) |
| Gestor de paquetes | winget (si falta, el script intenta instalarlo) |
| Red | Internet para winget, descargas y catalogo remoto; TLS 1.2 automatico |
| Navegador (opcional) | Cualquiera moderno (Edge, Chrome, Firefox) para la interfaz web; Edge viene con Windows 10/11 |
| Python | **No hace falta** (servidor HTTP nativo desde 4.14.0) |
| IA (opcional) | Ollama (11434) o LM Studio (1234) u otro servidor compatible OpenAI v1; modelo sugerido: `gemma4:e2b-it-qat` |
| NetAgent (opcional) | Servidor Ollama; **nmap**, **tshark**, **iperf3** instalables con winget |
| Datos auxiliares | `%LOCALAPPDATA%\ITToolBox\` |

El script es ASCII puro.

---

## 3. Caracteristicas completas

### 3.1 Aplicaciones (menu [1] Instalar, [2] Desinstalar, [3] Actualizar, [4] Catalogo)
- **Instalar** (`[1]`): seleccion multiple con casillas, categoria completa, pack completo, o desde script/URL.
- **Desinstalar** (`[2]`): seleccion o pack, con confirmacion escribiendo YES. Las apps Download se desinstalan buscando su desinstalador en el registro.
- **Actualizar todo** (`[3]`): `winget upgrade` (reintentar, segunda pasada **sin Administrador**, forzar pendientes, forzar una app por ID).
- **Tipos de instalacion:** `Winget`, `MSStore`, `Download` (.exe / .msi / .msix / .appx, detectado por la extension), `Script` (.ps1 remoto, siempre por HTTPS) y **`GitHub`** (4.15.0): `propietario/repo` o `propietario/repo|patron` (`*` `?`); al instalar se busca la **ultima version publicada** en la API de GitHub y el `.msi` / `.exe` se verifica con el SHA-256 (*digest*) que publica GitHub. Sin patron: el primer `.msi` (o `.exe`) x64.
- **Plantillas de parametros silenciosos:** NSIS, Inno Setup, MSI/generico, InstallShield o personalizado. Codigos 3010 y 1641 cuentan como exito.
- **Requisito previo estructurado** por app: paquete winget, otro instalador o script remoto.
- **Winget exacto (4.14.14):** instalar, desinstalar y requisitos usan `--exact` (nunca un paquete "parecido"); las apps MSStore van fijadas a `--source msstore`.
- **Integridad SHA-256 (4.14.14):** campo opcional `Sha256` en apps Download y en requisitos Download: el instalador solo se ejecuta si el hash coincide; sin hash se muestra el calculado. Se puede pegar el del fabricante o calcularlo (`C` en consola, boton *Calcular* en la web).
- **Desinstalacion segura de apps Download (4.14.14):** campo opcional `UninstallMatch` = `{ProductCode}` MSI (msiexec /x, exacto) o nombre exacto de *Aplicaciones* (con `*` `?`). Sin el, si varios programas coinciden con el nombre se pregunta cual; nunca se elige el primero en silencio.
- **Descripcion por app (4.14.12):** una linea (max. 300 caracteres) que dice que hace la app o para que sirve. En modo Verbose sale en gris detras del nombre en todas las listas de apps (instalar, desinstalar, packs, editar...), en *Ver detalle* y en *Editar* (`[7] Description`); se pide (opcional) al anadir una app. Se exporta, importa y sincroniza en el JSON (clave `Description`); un catalogo sin descripciones nunca borra las locales y un cambio solo de descripcion no marca un pack como distinto.
- **Descripcion automatica (4.15.0):** al anadir una app de winget (consola, *Verificar ID* en la web, `add_app` de la IA) se propone la descripcion de `winget show`.
- **Catalogo** (`[4]`): alta de apps desde busqueda en winget, por ID exacto verificado (`winget show`) o manual (URL de instalador / script); editar, borrar, mover entre categorias, ver detalle. Las ediciones trabajan sobre una copia: "Cancelar" descarta de verdad.
- **Categorias** (`[4]` > `C`): **crear una nueva vacia** (`[N]`; tambien en la interfaz web y con la accion de IA `add_category`), renombrar (se propaga a apps y packs), borrar (mover o eliminar sus apps; una vacia se borra directamente). Las vacias se guardan en el Modulo 2b y salen de el solas en cuanto una app las usa.
- **Packs** (`[4]` > `L`): crear, editar, renombrar, borrar, anadir/quitar apps; instalar y desinstalar un pack entero.

### 3.1b Progreso y estado (4.14.13)
- **Arranque en 6 pasos visibles** con barra: ajustes e idioma, winget, base de datos, sync de inicio, servicios y modo de inicio; termina con "Listo en Ns". Se elimino la pausa fija de 1 s y el idioma se carga primero (todos los mensajes salen traducidos). Arrancar la interfaz web muestra sus propios pasos.
- **Instalar / desinstalar** (menus, packs, web, IA): linea `[i/N] app`, barra global y "Terminado: N app(s) en T". *Actualizar todo*, instalacion forzada, `upgrade_apps` y `check_installed` de la IA muestran progreso; *Actualizar todo* indica el tiempo empleado.
- **Esperas sin porcentaje** (indicador `[|] texto  12s` en consola): respuesta del modelo de IA (Modo IA y NetAgent, ESC cancela), `winget search / show / list` y lectura de actualizaciones pendientes (en un runspace aparte; cancelables desde la web), herramientas externas de NetAgent (nmap, ping, shell) y resolucion de nombres.
- **Barridos ping** (NetAgent y escaneo de Wake on LAN) con porcentaje; **descargas** (sync de catalogo, scripts remotos) con conexion / KB / %.
- **Interfaz web 1.6.2:** el progreso llega estructurado (tambien desde los procesos *worker*) y se dibuja como una o varias barras arriba del panel de tarea (con % o indeterminada), nunca como texto de consola. Las tareas silenciosas (p. ej. *Comprobar instaladas*) muestran tras 1,2 s un aviso con spinner, estado y segundos.
- Si la salida esta redirigida no se dibuja nada (no ensucia logs).

### 3.1c Historial, inventario, tareas programadas y despliegue remoto (4.15.0)
- **Historial** (`[8]` > `H`, web Datos y sync > *Historial*, IA `show_history`): cada instalacion, desinstalacion, actualizacion, instalacion forzada y accion remota queda en `%LOCALAPPDATA%\ITToolBox\logs\history.jsonl` (fecha, usuario, PC, origen consola/web/IA/tarea, accion, app, resultado, codigo de salida). Filtro, exportar a CSV y borrar (YES). Rota a los 5 MB.
- **Inventario** (`[8]` > `I`, web Instalar > *Informe de inventario* o Datos y sync > *Inventario*, IA `inventory_report`): instalada o no, version instalada (`winget export --include-versions` o registro) y si hay actualizacion, de cada app del catalogo. Informe CSV + HTML en `%LOCALAPPDATA%\ITToolBox\reports`.
- **Tareas programadas** (`[9]` > `T`, web Servicios > *Tareas programadas*, IA `schedule_task` / `list_scheduled_tasks` / `delete_scheduled_task`): *UpgradeAll* (winget upgrade --all), *Sync* (catalogo desde el origen por defecto, solo cambios seguros, https) *Inventory* o *Wake* (Wake on LAN de PCs guardados; solo con el rol Orquestador, 4.32.0), diaria o semanal a una hora. Se crean en el Programador de tareas (`\ITToolBox\`) y ejecutan el script oculto con `-RunTask`: como tu usuario, elevado y con la sesion iniciada (no se guarda contrasena), o como **SYSTEM** sin sesion (4.29.0). Cada ejecucion deja un log (se guardan 30) y entradas en el historial.
- **Despliegue remoto por WinRM** (Instalar / Desinstalar > `R`, web *En otros PCs*, IA `deploy_apps` con riesgo *danger*): instala o desinstala las apps elegidas en otros equipos en paralelo. Comprueba WinRM primero, admite otras credenciales, localiza winget en el destino aunque no este en el PATH, descarga y verifica SHA-256 en cada PC y resuelve las apps GitHub localmente. Resultado por PC y app, y entradas en el historial. Las apps *Script* no se despliegan en remoto.

### 3.1d Remote Box: modo agente y orquestador (4.16.0; renombrado y ampliado en 4.18.0, menu `[R]`, seccion Tools)
Dos papeles dentro del mismo script. Las ordenes viajan por **WinRM** (PowerShell remoting, 5985) con una cuenta de administrador de Windows; ITToolBox anade la preparacion del equipo y el descubrimiento.
- **Agente** (*Este PC: modo agente* > Preparar; web *Remote Box* > *Preparar este PC*; IA `agent_mode`; sin interfaz: `ITToolBox.ps1 -EnableAgent [-Group x] [-AllowFrom LocalSubnet|Any|IPs/CIDRs] [-Workgroup]` y `-DisableAgent [-DisableRemoting]`): activa WinRM, limita el firewall de WinRM y de descubrimiento (UDP 47820) al ambito elegido (por defecto **tu subred**), copia el script a `%ProgramData%\ITToolBox\Agent` y registra una tarea **SYSTEM al arrancar** (`\ITToolBox-Agent\ITToolBox Agent`) que ejecuta `ITToolBox.ps1 -Agent`: un proceso oculto que **solo responde al descubrimiento** (nombre, version, SO, IPs, estado de WinRM; no ejecuta nada). Opciones: *grupo* (el orquestador debe usar el mismo) y *grupo de trabajo* (fija `LocalAccountTokenFilterPolicy=1` para administrar con un admin local). *Apagar* lo deja todo como estaba (WinRM opcional).
- **Orquestador** (`[R]` Remote Box; web *Remote Box*; IA `discover_pcs`): **Descubrir** envia un broadcast por cada subred local (y a las subredes / IPs extra que escribas, p. ej. `10.0.5.0/24`, porque los broadcast no cruzan routers), lista los PCs que ejecutan ITToolBox y los guarda en `%LOCALAPPDATA%\ITToolBox\fleet\known.json`. Con los PCs marcados: **Instalar / Desinstalar apps**, **Actualizar todo** (`winget upgrade --all`), **Probar conexion**. Tambien puedes anadir PCs a mano. Instalar / Desinstalar `[R]` y *En otros PCs* ofrecen elegir entre los PCs descubiertos.
- **Rol (4.18.0):** un PC es **Orquestador o Agente, nunca ambos**. El rol se elige en *Remote Box* (tarjetas de rol en la web; `[O]` / `[7]` en consola); activar uno bloquea el otro (menu, web, modo de inicio Agente, `-EnableAgent` y la IA lo rechazan con un mensaje) y hay que apagarlo para cambiar. Orquestador = bandera `%LOCALAPPDATA%\ITToolBox\fleet\role.json`; Agente = `agent.json` en ProgramData. Las funciones de orquestador (descubrir, instalar, energia, WoL) exigen el rol Orquestador (`Assert-ItbOrchestrator`). IA: `orchestrator_mode` (on / off / status).
- **Instalacion remota (4.18.0):** `[2]` Instalar en PCs combina **apps, packs y scripts** de la biblioteca (`Select-RemoteInstallItems`); en la web, dialogo *Instalar en PCs* con filtro y tres secciones. Los packs se expanden a sus apps (sin duplicados). Los scripts se ejecutan en cada PC con su propio PowerShell (5.1 o 7 segun el motor; los de enlace se descargan una vez aqui) y devuelven codigo de salida + ultima linea (`Invoke-RemoteScripts`). IA `deploy_apps` acepta `packs` y `scripts`.
- **Energia (4.18.0):** `[5]` Energia / web (botones por PC y barra masiva) / IA `remote_power`: **Encender** (Wake on LAN con la MAC guardada), **Apagar**, **Reiniciar**, **Reinicio / apagado programado** (`30s`, `30m`, `2h`, `1d` o `HH:mm`; maximo 30 dias) y **Cancelar** el programado; mensaje al usuario y `Forzar` opcionales. Apagar / reiniciar / cancelar usan `shutdown.exe` por WinRM (`Invoke-FleetPower`, `Invoke-FleetJob`); queda en el historial por PC.
- **Wake on LAN automatico (4.18.0):** el agente (4.18+) incluye en su respuesta `Mac` y `Bcast` de su NIC principal; el orquestador los guarda en `known.json`. `[W]` / *Anadir a Wake on LAN* / IA `pcs_to_wol` (`Add-FleetPcToWol`) crean el dispositivo WoL; si falta la MAC se obtiene por WinRM y, como ultimo recurso, de la cache ARP (`Resolve-FleetMac`). Tras *Descubrir* se ofrece anadir los PCs encontrados.
- **Examinar remoto y Obtener archivos (4.26.0):** en *Enviar archivos* el boton **Examinar remoto...** abre un selector de carpetas del PC remoto (si hay varios PCs eliges cual), se actualiza cada N s (la velocidad de comprobacion de Remote Box) y permite **crear carpeta** y elegirla como destino. **Obtener archivos** (web: barra de PCs seleccionados; consola `[G]`; op `fleet.get`; `Receive-FleetFiles`) copia archivos y carpetas completas de uno o varios PCs a una carpeta local (una subcarpeta por PC si son varios), con *Examinar remoto...* para marcar origenes y *Examinar...* para el destino local; progreso general y por archivo, sin limite de tamano.
- **Velocidad de comprobacion (4.25.0):** web *Comprobar cada* 5 / 10 / 20 s (defecto 10 s); consola `[T]` (3-600 s, ENTER = 10); IA `remote_check_interval` (cualquier valor 3-600 s). Se guarda en `fleet\settings.json` (`Get-FleetCheckSec` / `Set-FleetCheckSec`).
- **PCs sin agente (4.24.0):** los PCs que llegan desde Wake on LAN o se agregan a mano y no tienen agente salen en **rojo** ("Solo WoL - sin agente"): solo sirven para encender. La web comprueba en segundo plano cada 10 s (configurable) con un sondeo unicast al PC (`Test-FleetAgents`) y lo pone en verde con la version del agente en cuanto responde; la consola comprueba una vez al abrir el menu.
- **Comprobar apps instaladas (4.23.0):** `[I]` / web *Comprobar apps* (barra masiva) / IA `remote_inventory`: lectura sin cambios; compara el catalogo (todo o las apps elegidas) con lo instalado en los PCs (registro Uninstall + winget: ruta real en WindowsApps o, si falla bajo WinRM, una vez como SYSTEM con tarea programada temporal; `$script:RemoteInventorySb`), muestra instaladas / no instaladas con version por PC, deja historial por PC y un CSV en `reports`.
- **Lista compartida con Wake on LAN (4.22.0):** los dispositivos WoL y los PCs de Remote Box (con MAC) son una sola lista: lo que se agrega, escanea o descubre en un sitio aparece en el otro; los PCs sin MAC solo en Remote Box. Borrar en uno borra en el otro (y de los packs WoL). `Sync-FleetWol` se ejecuta al guardar cualquiera de las dos listas, al abrir Remote Box / WoL y al iniciar la web.
- **Enviar archivos (4.19.0):** `[F]` / web *Enviar archivos* (barra masiva) / IA `send_files`: copia archivos o carpetas de este PC (rutas locales) a una carpeta absoluta de los PCs remotos por una sesion WinRM (`Send-FleetFiles`: crea la carpeta, sobrescribe, sin limite de tamano: bloques de 1 MB por la sesion WinRM, barra general + barra por archivo, ETA y cancelacion). Resultado por PC en el historial.
- **Actualizar ITToolBox en los agentes (4.32.0):** `[U]` / web *Actualizar ITToolBox* (barra masiva; la tarjeta marca con flecha las versiones mas antiguas que el orquestador) / IA `remote_update`. `Update-FleetAgents`: `Get-ItbCleanScriptText` genera una copia LIMPIA de este script (secciones APPSCONFIG, CATEGORIES, LISTS, SYNCCONFIG, SCRIPTS, WOL, AI y NETAGENT en su valor por defecto: no salen catalogo, scripts, claves ni ajustes), `New-ItbUpdatePackage` la guarda en un temporal con SHA-256, se envia por WinRM a `ProgramData\ITToolBox\Agent\update` y `$script:RemoteAgentUpdateSb` (en el agente) verifica SHA-256 y sintaxis, guarda `ITToolBox.ps1.bak`, la definicion de la tarea (`rollback\task.xml`) y `agent.json`, para la tarea SYSTEM y procesos `-Agent` (y espera a que terminen), reemplaza, actualiza `agent.json`, arranca la tarea y comprueba que sigue en ejecucion y que la version nueva escribe su inicio en `agent.log`; si falla restaura .bak, `agent.json` y la tarea (la recrea desde el XML si falta) y comprueba que vuelve a funcionar; el error incluye el resultado de la tarea y las ultimas lineas de `agent.log`. Misma version = omitido; version mas nueva en el agente = rechazado salvo *Force*. Despues confirma con el beacon UDP. Resultado por PC en el historial.
- **Credencial manual (4.32.0):** en *Ejecutar con* (web) aparece *Manual: escribir usuario y contrasena ahora* (campos usuario/contrasena; viaja como `manual:<b64>:<b64>` por la API local, `Resolve-FleetAuthFor`, nunca se guarda); en consola `[A]` o `[M]`; el explorador remoto tambien lo pide.
- **Tarea programada Wake on LAN (4.32.0):** tipo `Wake` en *Tareas programadas* (consola, web, IA `schedule_task` con `computers`): solo disponible con el rol Orquestador. `Get-ItbWakeList` resuelve MAC/broadcast al crear la tarea (`-WakeList "PC=MAC@bcast;..."`), asi funciona tambien como SYSTEM; sin PCs = todos los conocidos con MAC. La ejecucion (`Invoke-ItbRunTask` 'Wake') envia los paquetes y deja historial `Scheduled wake`.
- **Explorador remoto (4.20.0):** `[E]` / web *Archivos remotos* (boton de la tarjeta del PC) / IA `remote_files`: examina unidades y carpetas del PC remoto, crea carpetas y archivos, edita texto (max 5 MB, listado 5000 entradas), renombra, elimina (rechaza raices y carpetas del sistema: Windows, Program Files, ProgramData, Users), sube (`Send-FleetFiles`) y descarga (`Receive-FleetFile`, sin limite, con barras de progreso). Todo con los permisos de la cuenta elegida (`Invoke-FleetFs`, bloque `$script:RemoteFsSb`). Operaciones mutantes quedan en el historial.
- **Selector de archivos local (4.20.1):** en la web, los dialogos *Enviar archivos*, *Subir* y *Descargar* tienen **Examinar...** para elegir rutas de ESTE PC (op `local.list`, `Get-ItbLocalList`); se pueden marcar varios archivos / carpetas o elegir la carpeta destino de una descarga.
- **Gestor de credenciales (4.20.0):** `[C]` / tarjeta *Credenciales* de la web / IA `list_credentials` (nunca devuelve contrasenas). Cada credencial = nombre, usuario, contrasena protegida con **DPAPI** de Windows (solo este usuario en este PC puede usarla), nota y lista de PCs (`*` = todos, incluido este). Fichero `%LOCALAPPDATA%\ITToolBox\fleet\creds.json`. Requiere Windows.
- **Ejecutar con (4.20.0):** toda accion remota (instalar, scripts, energia, enviar archivos, explorador, probar conexion) acepta `-Auth`: `current` (permisos del propio script, p. ej. admin; por defecto), `ask` (usuario y contrasena en consola), `auto` (la credencial asignada a cada PC; sin asignar = actual) o el nombre de una credencial guardada. Los PCs se agrupan por credencial (`Split-FleetAuth`, `Invoke-FleetAuthSplit`). IA: parametro `credential`.
- **Estado y credencial por PC (4.29.0):** los PCs que no responden salen en rojo *Sin conexion* (ping / 5985 / 445 / 135); cada PC puede tener su credencial por defecto (`Cred` en `known.json`), que *Ejecutar con* usa por defecto. La exportacion / importacion incluye la seccion *Remote* (PCs, logins sin contrasenas, intervalo; `Merge-FleetImport`).
- **Defender (4.32.1):** al preparar el agente se anade una exclusion de Microsoft Defender para `%ProgramData%\ITToolBox\Agent` antes de copiar el script (se quita al apagar el modo agente). Si el estado dice que falta el script del agente, revisa *Seguridad de Windows > Historial de proteccion*.
- **Ayuda WinRM**: el cliente arranca el servicio WinRM y, fuera de dominio, ofrece anadir los destinos a *TrustedHosts*; un fallo explica la causa probable (acceso denegado, nombre, firewall / agente apagado). Guia integrada: `[R]` > `[8]` y tarjeta *Como funciona* de la web.
- **Modo de inicio "Modo Agente" (4.17.0):** opcion `[4]` de la pantalla de inicio (o *Ajustes > Modo de inicio*, tambien en los ajustes de la web). Activa directamente el modo agente (reutiliza el ambito / grupo guardados; fuera de dominio permite administradores locales remotos, y *Apagar* lo revierte) y muestra el estado: `LISTO` = este PC puede ser descubierto y controlado desde el orquestador. `[R]` refrescar, `[O]` apagar, `[M]` menu principal, `[Q]` salir (el agente sigue en segundo plano).

### 3.2 Datos y sync (menu [8])
- **Sincronizacion de catalogo remoto** (`[1]`): descarga el JSON, comprueba SHA-256 opcional, muestra vista previa (nuevo / cambiado / igual / solo local) y permite: *Anadir nuevos*, *Anadir + actualizar*, *Elegir uno a uno* o *Espejo* (hace el PC identico al catalogo; exige escribir MIRROR).
- **Origen por defecto:** dentro de Sync, `[3]` lo cambia y `[4]` lo **restablece**: si este PC tiene un catalogo servido por el servidor HTTP local usa `http://127.0.0.1:<puerto>/<catalogo>.json`; si no, el **enlace integrado** (Google Drive, `$BUILTIN_CATALOG_URL`).
- **Enlaces de nube convertidos solos:** Nextcloud / ownCloud, Google Drive, OneDrive personal y SharePoint, Dropbox y GitHub (`/blob/` -> raw). El archivo debe compartirse como **"Cualquiera con el enlace"**.
- **Certificados HTTPS** (Sync > `[5]`): si el servidor presenta un certificado rechazado, se muestra el motivo y se puede fijar *ese certificado exacto* por huella SHA-256 (por host:puerto).
- **Exportar / Importar** (`[2]`) unificado de **Apps, Packs, Scripts y Wake on LAN** (cualquier combinacion; por defecto todo), desde archivo o URL.
- **Ajustes de la app (4.14.9):** la exportacion / importacion incluye la seccion *Ajustes de la app* (objeto `Settings`): aspecto de la interfaz web (tema, acento, densidad, texto, pagina de inicio, terminal) y su servidor (puerto, LAN), proveedores de IA (nombre, tipo, URL, modelo, activo) y ajustes de IA, NetAgent (servidor, modelo, acciones personalizadas), ajustes de sync (origen, sync al iniciar, certificados), servidor HTTP y categorias vacias. Las claves API **no** se exportan salvo que lo marques (van en texto claro, con aviso). Al importar eliges los grupos, revisas (se muestran los comandos de las acciones de NetAgent) y confirmas con YES; proveedores y categorias se combinan. Al exportar viene desmarcada para que un AppsDB.json publicado no lleve ajustes personales; con todo marcado el archivo se llama `ITToolBox_Backup_<fecha>.json`.
- **Sincronizacion al inicio** (`[3]`): secciones (Apps, Scripts, WoL), un origen compartido o uno por seccion, modo **Preguntar** o **Auto** (solo cambios seguros), servidor local automatico, carpeta a compartir.
- **Seguridad del catalogo:** limite de tamano (5 MB), maximo de apps/packs/scripts, validacion de cada entrada, texto saneado. Un catalogo vacio nunca puede vaciar tu base de datos.
- **Reiniciar base de datos** (`[R]`) con confirmacion.
- **RESTABLECER DE FABRICA** (`[X]`, tambien la accion de IA `factory_reset`): borra apps, packs, scripts, Wake on LAN, certificados, origenes recientes, historial y ajustes de sync, proveedores / claves / ajustes de IA, estado de NetAgent y ajustes del servidor HTTP. Exige escribir `RESET`.
- **Importar un `winget export -o archivo.json`** de otro PC (4.15.0): sus paquetes pasan al catalogo (categoria *Imported (winget export)*) y a un pack listo para reinstalar.
- Formatos antiguos de exportacion se aceptan (`AppManagerDB`, solo `AppsConfig`, un `List`, lista suelta de apps).

### 3.3 Scripts PowerShell (menu [5])
- Guarda scripts **dentro del archivo** (base64) o como **enlace HTTPS**.
- Alta desde archivo `.ps1`, pegando codigo (termina con `:END`) o desde URL; ver, editar, borrar, exportar/importar JSON.
- `[6]` ejecuta un script **sin guardarlo** (URL, archivo o pegado).
- Motor por script: **Cualquiera / PowerShell 5.1 / PowerShell 7+**. Se ejecutan en un **proceso hijo** con permisos elevados; `exit` no cierra ITToolBox y los argumentos nunca pasan por `Invoke-Expression`. Su salida se muestra y el resultado es el real.
- **Todo codigo nuevo o modificado se muestra y exige YES** (con SHA-256) antes de guardarse o ejecutarse.

### 3.4 Wake on LAN (menu [6])
- Dispositivos (Nombre / MAC / difusion opcional / puerto UDP / IP) y **packs** de dispositivos.
- **Pantalla en vivo:** cada 5 s comprueba quien esta online (ping o `Get-NetNeighbor`), con IP y nombre.
- **Escaneo de red** (`[S]`): ping a las redes locales (hasta /24), lee vecinos, resuelve nombres y permite guardar dispositivos. `[G]` gestiona dispositivos y packs.
- Paquete magico por **todas las redes activas**, dos veces; `[M]` para MAC manual. Importar / exportar JSON.

### 3.5 NetAgent (menu [7])
Agente de red en lenguaje natural sobre un Ollama local o de la LAN, **y herramienta de red usable sin IA**. `[1]` acciones rapidas y presets (sin IA), `[2]` agente con IA, `[3]` autotest sin conexion.
- **Modulo bajo demanda (4.34.0):** el codigo de NetAgent es `modules/ITToolBox.NetAgent.ps1`, no forma parte de `ITToolBox.ps1`. La primera vez que se abre NetAgent (consola, web, IA) se toma de una carpeta `modules` junto al script, de la cache (`<carpeta de datos>\modules\ITToolBox.NetAgent-<version>.ps1`) o se descarga de `https://raw.githubusercontent.com/dasehe/ittoolbox/v<version>/modules/ITToolBox.NetAgent.ps1`, y solo se carga si su SHA-256 coincide con el que lleva el script (`$script:NA_ModuleSha256`). La pagina web muestra *Cargando el modulo NetAgent...* y la descarga en el panel de tareas, y despues se abre como siempre. Los ajustes, acciones propias y presets siguen guardados en el script (bloque NETAGENT).
- **Version del modulo (4.35.0):** por defecto se usa el modulo de la **ultima version publicada** (al abrir NetAgent se leen las etiquetas de GitHub; si la mas nueva no tiene modulo se usa la anterior). Consola `[7]` > `[5]` y web NetAgent > *Version del modulo* muestran las 3 ultimas etiquetas (ultima publicada, este ITToolBox, cargada) para fijar una, o *Siempre la ultima publicada*. La eleccion es el ajuste de NetAgent `ModuleVersion`. Las versiones que conoce este ITToolBox se comprueban con su SHA-256 incorporado (`$script:NA_ModuleHashes`); las mas nuevas, con el archivo `.sha256` publicado en la misma etiqueta. Un modulo de otra API no se carga.
- **Idioma (4.36.0):** el modulo esta escrito en ingles, como el resto de ITToolBox; con el programa en espanol sus textos (acciones, parametros, presets integrados, paneles, mensajes, ayuda) salen del paquete de idioma es-ES.netagent (4.37.2; solo se descarga si el programa esta en espanol y se usa NetAgent; ante un error se mantiene el ingles y se avisa), y lo que no este traducido se muestra en ingles. Los modulos 4.35.0 y anteriores (solo si se eligen a proposito) siguen en espanol. Los comandos con barra funcionan en ingles (`/help`, `/actions`, `/file`...) y en espanol (`/ayuda`, `/acciones`, `/archivo`...).
- **Sin IA (4.30.0):** `Invoke-NetAgent -NoAI` / `[1]`; dentro del chat de IA, `/rapido`. Lista numerada de acciones por grupos (Red local, Wi-Fi, Descubrimiento, Diagnostico, DNS, Conexiones y seguridad, Archivos, Otras); pregunta los parametros uno a uno con su valor por defecto (`!` cancela) y confirma las acciones `[!]` segun su riesgo. **Presets** = accion + valores: vienen 6 predefinidos (Mi Wi-Fi, Hay internet?, IPs publicas, equipos vivos, ping 8.8.8.8, resolver google.com) y puedes guardar los tuyos (`P<n>` ejecuta, `E` cambia los valores al vuelo, `D<n>` borra los propios). Se guardan en `NA_State.Presets` y viajan con la exportacion de ajustes (grupo NetAgent). Web: pagina NetAgent con lista de acciones, presets y formulario (ops `netagent.plan` / `netagent.run` / `netagent.preset`; vista previa y confirmacion antes de acciones con riesgo).
- **Opciones avanzadas (4.31.0):** consola `[7]` > `[4]` (o `[A]` en el menu rapido) y web NetAgent > *Advanced options*: **crear, modificar, duplicar y borrar acciones** (titulo, descripcion, riesgo, interprete powershell / cmd, comando con marcadores `{nombre}` que pasan a ser parametros, tiempo maximo y parametros `nombre | tipo | required/optional | descripcion`). Las integradas de tipo comando se editan por completo (se guarda una copia modificada con el mismo nombre; *Restore original* la quita); las de codigo nativo se duplican para cambiar titulo, descripcion, riesgo o parametros; borrar una integrada se puede deshacer (*Bring back deleted built-ins*). Todo se guarda en la app y viaja con la exportacion / importacion de ajustes (grupo NetAgent: `Custom`, `Deleted`, `Presets`). Las acciones se muestran con **titulo legible** (no el nombre interno), por grupos, ordenadas y con buscador. Una accion sin descripcion se describe por lo que ejecuta, y la IA (`netagent_list` / `netagent_run`, y el chat de NetAgent) deduce si es lo que el usuario necesita.
- **Pagina web NetAgent (4.31.0):** arriba el boton **Start NetAgent**, *Advanced options*, autotest y el proveedor / modelo; debajo, acciones y presets.
- **Ocultar ventana de PowerShell:** retirado en 4.33.0 (no funcionaba de forma fiable; se elimino tambien el codigo P/Invoke de ventanas y el latido de la pagina).
- **Modo IA con acceso a todo (4.30.0):** acciones `netagent_list` y `netagent_run` (cualquier accion o preset de NetAgent, parametros `clave=valor`, mismas salvaguardas) y `call_function` (cualquier funcion definida en el script, siempre con aprobacion YES; se localiza con `find_in_script`).
- **Acciones (~37):** ping_sweep, ping_host, discover_network, scan_network_detailed, port_scan, test_port, arp_table, public_ip, local_networks, wifi_info, wifi_profiles, list_interfaces, adapters_status, adapter_traffic, ipconfig_all, routing_table, gateway_check, dns_servers, dns_lookup, dns_lookup_server, reverse_dns, traceroute, path_mtu, http_check, internet_check, listening_ports, active_connections, firewall_status, smb_shares, wake_on_lan, flush_dns, check_tools, y de archivos: list_files, read_file, search_files.
- Acciones PowerShell / cmd; las personalizadas admiten `shell`: `powershell` o `cmd`. Wi-Fi con `netsh wlan`.
- **Archivos de referencia:** `/archivo <ruta>`, `/archivos`, `/usar <n|todos>`, `/quitar` (txt, csv, tsv, xlsx, docx, json, log). `lookup_connected_ap` cruza el escaneo Wi-Fi con tu lista por MAC/BSSID.
- **Consolas de AP:** `/api 1` = **Cisco Meraki Dashboard**. Previstas: UniFi, Aruba, Omada, Ruckus, Catalyst/WLC 9800, Mist, FortiGate, Zyxel Nebula, ExtremeCloud IQ.
- **Modelos pequenos (4.14.8):** si el modelo escribe la accion en vez de llamarla ("Ejecutando `discover_network`...", JSON o una plantilla de resultados), NetAgent la ejecuta de verdad (toma IP / rango, puerto o dominio de la peticion) o le pide que la llame bien; ademas solo envia las acciones relacionadas con la peticion (max. 12 + meta).
- **Aprendizaje:** si no sabe hacer algo, investiga en la web o te deja ensenarle el comando. `/salir` mata todos los procesos hijos.
- Riesgo por accion: `safe` o `confirm`. Herramientas faltantes (nmap, tshark, iperf3) con winget (solo software libre).

### 3.6 Modo IA (menu [A])
- Menu: `[1]` chat, `[2]` proveedores y modelos, `[3]` instalar / configurar Ollama o LM Studio (winget), `[4]` iniciar Ollama en segundo plano, `[5]` autotest sin modelo.
- **Proveedores:** Ollama (`/api/*`) y compatibles OpenAI v1 (LM Studio, llama.cpp, vLLM, LocalAI, OpenAI...), locales o en red.
- **~80 acciones** agrupadas en: core, catalogo, instalar, packs, datos, servicios, scripts, wol, ia, ajustes, ayuda (`help_topic`, `explain_error_code`) y navegacion.
- **Nombres tolerantes a errores:** si no hay coincidencia, la IA dice que **no la ha encontrado**, ofrece las **coincidencias mas aproximadas** y, como otra opcion, **buscarla** en Winget / Store. No busca ni instala hasta que el usuario elige.
- **Descripciones (4.14.12):** `list_apps` muestra la descripcion de cada app y su busqueda tambien mira en ella; `app_info` y los resumenes de `add_app` / `edit_app` la muestran, y ambas aceptan `description`. Puedes preguntar *"para que sirve Tftpd64"* o *"que app tengo para medir ancho de banda"*.
- **Modelo de seguridad:** solo acciones registradas; riesgo `safe` (se ejecuta), `confirm` (plan + s/N) y `danger` (escribir YES). Los nombres los resuelve el **codigo**; la IA nunca inventa IDs. Claves API cifradas con DPAPI.
- **Comandos del chat:** `/ayuda`, `/nuevo`, `/estado`, `/modelo`, `/proveedor`, `/herramientas`, `/idioma`, `/log`, `/salir`.

### 3.7 Servicios en segundo plano (menu [9])
`[1]` Servidor HTTP, `[K]` KILL del servidor HTTP y procesos huerfanos.
- **Servidor HTTP nativo** (PowerShell + HttpListener, `ittoolbox-httpd.ps1` en la carpeta de datos; **sin Python**) como proceso **oculto y persistente**: estado en archivo, se readopta al reiniciar, "seguir al salir", arranque automatico, **KILL** para huerfanos (tambien servidores python de versiones anteriores). Solo escucha en localhost salvo que actives acceso LAN (se anade la regla de firewall `ITToolBox HTTP server (TCP <puerto>)`, perfiles Dominio y Privado, y se quita al pararlo).
- Desde el servidor: importar un archivo servido, fijarlo como **origen por defecto**, ejecutar un `.ps1` servido, abrir la carpeta en el Explorador, publicar.

### 3.8 Ajustes (menu [S])
`[1]` Idioma (**ingles, por defecto**; **espanol (Espana, es-ES; se descarga el paquete)**; otro idioma traducido por la IA; exportar/importar `<datos>/i18n/<idioma>.json`). `[2]` Modo de inicio: Preguntar / **UI Mode** / **Verbose Mode** / **AI Mode**. Cada opcion esta en un solo sitio: sync al inicio y certificados en Datos y sync, arranque del servidor HTTP en Servicios, proveedores de IA en Modo IA.

### 3.9 Interfaz web (menu [W], `-UI`)
- **Arranque:** `.\ITToolBox.ps1 -UI` (opciones `-Port N`, `-Lan`, `-NoBrowser`); tambien menu principal `[W]`, pantalla de inicio (`[1]` UI Mode) o Ajustes > Modo de arranque = UI. Se abre el navegador por defecto (como usuario de escritorio, no elevado). En la consola: `[O]` reabre el navegador, `[Q]` detiene la interfaz y vuelve al menu clasico.
- **Menu lateral** (mismo orden que la consola): *General:* Inicio | Modo IA. *Software:* Instalar | Desinstalar | Actualizaciones | Catalogo. *Herramientas:* Scripts | Wake on LAN | NetAgent. *Sistema:* Datos y sync | Servicios | Ajustes. Cada menu clasico pertenece a una sola pagina y se abre con el boton de **menu clasico** de la barra superior (en Catalogo y Datos y sync depende de la pestana abierta). La pagina **Acciones** esta oculta (Ctrl+K, o Ajustes > Comportamiento > "Mostrar la pagina Acciones").
- **Paginas:** Inicio (resumen, sistema, servicios, acciones rapidas, tareas recientes) | Modo IA (chat, proveedores, consola IA) | Instalar (mosaico o lista, filtros, comprobar instaladas, packs, categorias, instalar desde un script) | Desinstalar (filtros y seleccion propios; tras "Comprobar instaladas" solo las instaladas; packs; desinstalar con un script) | Actualizaciones (pendientes, actualizar todo, forzar seleccionadas, segunda pasada sin admin) | Catalogo (alta / edicion / borrado / mover, busqueda winget, verificar ID, plantillas silenciosas, prerrequisitos, **descripcion**, categorias, packs) | Scripts | Wake on LAN | NetAgent (agente en el panel de tareas, autotest) | Datos y sync | Servicios | Ajustes.
- **Descripciones (1.6.1):** la descripcion de cada app aparece bajo el nombre en los mosaicos de Instalar / Desinstalar y en la tabla del Catalogo, en el tooltip y en el formulario de la app (campo *Descripcion*); la busqueda de apps tambien busca en ella.
- **Todo es interfaz (1.4.0):** las preguntas del codigo clasico ya no salen como texto de consola: se muestran como **dialogos** construidos a partir de la pantalla (titulo, texto, elementos `[x]` como interruptores, opciones `[K]` como botones o lista, listas numeradas, confirmaciones YES como *Confirmar / Cancelar*, Y/N como *Si / No* y un campo de texto cuando se pide un valor). Las tareas muestran un estado compacto con el resultado; la salida de consola queda en *Detalles* (o Ajustes > Terminal > "Mostrar la salida de consola de las tareas"). NetAgent y la consola IA siguen en terminal (son chats). El modo Verbose (consola) no cambia y el Modo IA confirma con *Si / No* en la web (s/N en consola).
- **Proveedores y modelos de IA (1.5.0):** gestor nativo accesible desde Modo IA, Ajustes y NetAgent: lista, anadir / editar (atajos Ollama local / LAN, LM Studio, OpenAI; tipo, URL, clave API), el **modelo se elige de la lista que devuelve el servidor** (se carga sola y muestra si conecta), activar y quitar. NetAgent tiene su tarjeta *Modelo de NetAgent* (servidor de cualquier proveedor + modelo de su lista). En el chat web, si falta proveedor o modelo, o no conecta, sale un aviso claro con boton al gestor.
- **Tareas en paralelo (1.6.0):** las tareas largas se ejecutan en su **propio proceso PowerShell oculto** (el mismo script en modo *worker*, que habla con el servidor por HTTP con una clave privada), asi que pueden ir varias a la vez: p. ej. NetAgent escaneando + actualizar apps + exportar. Solo esperan las que tocan lo mismo: software (instalar / desinstalar / actualizar / ejecutar scripts), catalogo, scripts, Wake on LAN, ajustes, servidor HTTP o NetAgent; los menus clasicos y las acciones de IA son exclusivos. Si chocan sale el aviso *Ver la tarea / Detenerla y continuar / Cerrar*. Las tareas cortas (guardar una app, verificar un ID, comprobar instaladas...) siguen en el proceso principal. El script lo escribe un solo proceso a la vez (mutex) y, cuando un worker cambia datos, el proceso principal los recarga antes de seguir. Varios paneles de tarea: uno visible y el resto en segundo plano; el boton de tareas de la barra superior muestra cuantas hay y las lista.
- **Autogenerada:** la pagina se construye con `/api/state`. **Acciones** crea un formulario para cada accion del registro de IA a partir de su esquema, con vista previa del plan y confirmacion por riesgo (`danger` exige escribir YES).
- **Tareas:** lo largo se ejecuta como tarea con panel de terminal (colores de la consola, salida de winget, progreso). Cada pregunta del codigo clasico (`Read-Host`) aparece en el panel con botones sugeridos (`[1]`, `[V]`, YES, Y/N, `q`, `/salir`...). Se puede minimizar, maximizar y **cancelar**: Cancelar termina cualquier tarea en segundos, aunque este esperando una respuesta o reintentando en bucle (solo responde lo que sale de la pantalla: `q`, `/salir`, `V`, ENTER=volver; cualquier otra pregunta aborta la tarea), y se puede lanzar otra enseguida.
- **Configurable:** tema (sistema / claro / oscuro), 7 colores de acento, densidad, tamano de texto, barra lateral contraida, pagina de inicio, confirmar antes de instalar, cerrar tareas terminadas, refresco de WoL, terminal (historial, hora, tamano), idioma de la interfaz y del programa, puerto / LAN / abrir navegador. Paleta de comandos con `Ctrl+K`.
- **LAN por HTTPS (1.7.0):** con `-Lan` el HTTP sin cifrar queda solo en `127.0.0.1`; la red se sirve por **HTTPS** en el siguiente puerto libre con un certificado autofirmado (`LocalMachine\My`, *ITToolBox Web UI*, nombre del equipo + IPs, 2 anos) enlazado con `netsh http sslcert` mientras la interfaz esta en marcha. La consola muestra su SHA-256 para comprobarlo cuando el navegador avise. Cookie `Secure`. Si el enlace falla, vuelve a HTTP con aviso.
- **Autotest:** `.\ITToolBox.ps1 -UISelfTest` (pagina embebida, operaciones, puente de preguntas, cancelacion, ida y vuelta HTTP real, servidor de archivos nativo).

---

## 4. Especificaciones tecnicas

### 4.1 Arquitectura
Un unico script monolitico organizado en modulos:

| Modulo | Contenido |
|---|---|
| 1 | Configuracion inicial, variables globales, version |
| 2 | Base de datos de apps (`AppsConfig`) |
| 2b | Categorias vacias (`CategoriesConfig`) |
| 3 | Packs (`PredefinedLists`) |
| 4 / 4b / 4c / 4d | Ajustes de sincronizacion, biblioteca de scripts, Wake on LAN, ajustes de IA |
| 5 / 6 | Motor visual (incl. progreso: `Show-Progress`, `Show-BusyTick`, `Invoke-Busy`, `Invoke-AppBatch`) y motor de seleccion generico (`Invoke-SelectionMenu`, descripcion por elemento con `Write-SelectionDesc`) |
| 7 | Persistencia de datos (autoescritura segura) |
| 8 | Utilidades: winget, descargas, certificados, dialogos, JSON, enlaces de nube |
| 9 / 9b / 10 / 11 / 12 | Instalar/desinstalar (incl. GitHub), historial, inventario, tareas programadas y despliegue remoto, CRUD de apps, categorias, packs |
| 13 / 14 | Copia JSON y sincronizacion de catalogo remoto |
| 14b / 14c / 14d | Biblioteca de scripts, Wake on LAN, NetAgent |
| 14e | Asistente IA (secciones AI-1 a AI-9) |
| 15 / 14f | Cableado de menus; servicios (servidor HTTP nativo `HTTPD_Code`), datos y sync, menus |
| **15b** | **Interfaz web:** listener HttpListener en un runspace propio (pagina, estado, log de tareas, respuestas) + cola hacia el hilo principal, que ejecuta las mismas funciones del motor; tabla de operaciones `UI-Op`; captura de salida (`*>&1`) y puente de `Read-Host` / `Clear-Host` / `Out-Host` / `Write-Progress` (proxies globales, activos solo con la interfaz en marcha); pagina HTML/CSS/JS embebida (`$script:UI_Html`, ASCII puro) |
| 16 | Arranque |

### 4.2 Autopersistencia
El script se **reescribe a si mismo** entre marcadores `# <<NOMBRE_START>>` / `# <<NOMBRE_END>>`: `APPSCONFIG`, `CATEGORIES`, `LISTS`, `SYNCCONFIG`, `SCRIPTS`, `WOL`, `AI`, `NETAGENT`. **No mover ni borrar los marcadores.**
Garantias (`Update-ScriptSection`): marcadores solo al inicio de linea; el script nuevo se pasa por el parser y **no se escribe nada si hay errores**; escritura atomica en UTF-8 con BOM (Windows PowerShell 5.1 lee bien cualquier caracter); respeta CRLF/LF; literales con comillas simples.
Cada app se guarda como `@{Name=...; ID=...; Type=...; Category=...; Params=...; Prereq=@{...}; Description=...}` (las entradas antiguas sin `Description` se cargan con la descripcion vacia).

### 4.3 Interfaz web: API interna
- `GET /?t=<clave>` -> cookie `itb<puerto>` HttpOnly SameSite=Strict y redireccion a `/`. Sin cookie: 401.
- Progreso de tareas: entradas de log de tipo `prog` con `{id, a, s, p, e}` (actividad, estado, %, fin), generadas por el proxy de `Write-Progress`.
- `GET /api/state` (instantanea JSON publicada por el hilo principal tras cada cambio; cada app incluye `Description`), `GET /api/ping` (ocupado, tarea, secuencia), `GET /api/job?id=&from=` (log incremental, pregunta pendiente, resultado).
- `POST /api/run {op, args}`: operacion rapida (respuesta directa) o tarea (devuelve su id). `POST /api/job/answer {id, pid, value}` y `/api/job/cancel {id}`. Los POST exigen cabecera `X-ITB: 1` y Origin igual al Host. Con una tarea en marcha, `/api/run` responde 409.
- Ajustes: `<datos>/services/webui.json` (puerto, LAN, abrir navegador) y `webui-prefs.json` (preferencias de la interfaz).

### 4.4 Formato del catalogo JSON
```json
{ "Format": "ITToolBoxDB", "SchemaVersion": 1, "ExportVersion": "4.14.12",
  "ExportDate": "...", "AppsConfig": [ <app> ], "Lists": [ <pack> ],
  "Scripts": [ <script> ], "WolDevices": [ ... ], "WolPacks": [ ... ],
  "Settings": { "WebUI", "AI", "NetAgent", "Sync", "HttpServer", "Categories" } }
```
- `<app>` = `{ Name, ID, Type (Winget|MSStore|Download|Script|GitHub), Category, Params, Prereq:{Type,ID,Params[,Sha256]}, Description, Sha256, UninstallMatch }` (todos los nuevos opcionales: `Description` max. 300; `Sha256` 64 hex y `UninstallMatch` solo para Download; los JSON sin ellos se siguen aceptando y nunca borran los valores locales al sincronizar)
- `<pack>` = `{ Name, Apps:[<app>] }`
- `<script>` = `{ Name, Category, Engine (Any|5.1|7), Source (Embedded|Url), Url, Params, Description, Code }`
- Apps se comparan por ID (sin distinguir mayusculas), packs y scripts por nombre.
- Las apps de tipo `Apt` de catalogos de 4.13.x no son validas y se rechazan al importar o sincronizar.

### 4.5 Limites y valores por defecto
Catalogo max. 5 MB, 2000 apps, 200 packs, 500 scripts; script individual max. 262144 caracteres; descripcion de app max. 300 caracteres; Wake on LAN max. 1000 dispositivos y 200 packs; descarga con timeout de 20 s; WoL puerto UDP 9; servidor HTTP puerto 8080; interfaz web puerto 8765 (si esta ocupado prueba los siguientes); IA: max. 8 pasos por peticion y 6 turnos de historial; NetAgent avisa a partir de 1024 hosts.

### 4.6 Seguridad
- Codigo remoto (scripts, apps tipo Script, scripts de catalogo): vista previa + YES, una vez por URL y sesion.
- Avisos `[SCRIPT]`, `[DL]`, `[HTTP]` junto a las entradas de riesgo; aviso fuerte para origenes HTTP sin cifrar.
- Certificados fijados por huella, nunca "ignorar errores".
- Claves de API cifradas con DPAPI (solo tu usuario de Windows). La clave de Meraki solo en memoria.
- IA: sin ejecucion libre, confirmacion por nivel de riesgo, nombres resueltos por codigo.
- Las descripciones se sanean como el resto de textos (sin caracteres de control ni bidi) y se escapan siempre en la interfaz web.
- Historial de auditoria local (`history.jsonl`) de todas las acciones de software, incluidas las remotas y las de tareas programadas.
- Despliegue remoto: WinRM con Kerberos de tu cuenta o credenciales pedidas en el momento (nunca se guardan); confirmacion YES / *danger*.
- Interfaz web: solo 127.0.0.1 por defecto; en LAN, HTTPS con certificado propio; clave aleatoria de un solo uso en el enlace -> cookie HttpOnly SameSite=Strict; POST con cabecera propia y comprobacion de Origin; comprobacion de Host (DNS rebinding); Content-Security-Policy estricta, sin recursos externos; los textos se escapan siempre. El navegador solo puede pedir operaciones registradas; se conservan las confirmaciones del codigo clasico (YES, revision de scripts, MIRROR). Con `-Lan` cualquiera que tenga el enlace puede usarla: compartelo solo en redes de confianza.

---

## 5. Manual de usuario

### 5.1 Primer arranque
0. Las versiones se entregan **limpias** (sin apps, packs, scripts, WoL, certificados ni proveedores; solo el enlace de catalogo por defecto): al arrancar, sincroniza desde el origen por defecto o importa tu JSON. Para volver a ese estado: `[8]` > `X`.
1. Guarda `ITToolBox.ps1` en una carpeta con escritura (se reescribe a si mismo).
2. Abre **PowerShell como Administrador** y ejecuta `.\ITToolBox.ps1` (si hace falta, `Set-ExecutionPolicy Bypass -Scope Process`).
3. Pantalla de inicio con tres opciones: `[1]` **UI Mode** (interfaz web, ENTER), `[2]` **Verbose Mode** (menus de consola) y `[3]` **AI Mode**. Para no verla y entrar siempre en uno: `[S]` > `[2]`.
4. El programa arranca en **ingles**. Para espanol (Espana): `[S]` > `[1]` > `[2]`, o en la web Ajustes > *Idioma del programa* / *Idioma de la interfaz*; la primera vez se descarga el paquete de espanol de la etiqueta Git de esta version (unos segundos, panel de tareas en la web) y despues se usa sin conexion.
5. Si falta winget, el script intenta instalarlo.

### 5.2 Menu principal
Mismo orden y nombres que la barra lateral de la interfaz web:

| Grupo | Opciones |
|---|---|
| SOFTWARE | `[1]` Instalar aplicaciones · `[2]` Desinstalar · `[3]` Actualizar (winget upgrade) · `[4]` Catalogo (apps, categorias, packs) |
| HERRAMIENTAS | `[5]` Scripts de PowerShell · `[6]` Wake on LAN · `[7]` NetAgent · `[R]` PCs remotos |
| SISTEMA | `[8]` Datos y sync · `[9]` Servicios en segundo plano · `[S]` Ajustes |
| INTERFACES | `[A]` Modo IA · `[W]` Interfaz web |
| | `[Q]` Salir |

Convenciones: en las listas, **numero** = marcar/desmarcar, **T** = todo, letra de accion = ejecutar sobre lo marcado, **V** = volver. Si una app tiene descripcion, se muestra en gris detras de su nombre (recortada al ancho de la consola).

### 5.3 Tareas habituales
**Instalar varias apps:** `[1]` > Catalogo > marca con numeros > `I`.
**Instalar un pack:** `[1]` > Pack > elige > `I`.
**Anadir una app de winget:** `[4]` > `[2]` > escribe el nombre > elige > categoria > parametros / requisito / descripcion (opcionales). Para un ID exacto escribe `M`.
**Crear una categoria:** `[4]` > `C` > `N` > nombre (en la web: Catalogo > Categorias > Nueva categoria).
**Anadir un instalador propio:** `[4]` > `[3]` > URL directa (.exe / .msi) > categoria > parametros > descripcion (opcional).
**Verificar un instalador propio:** `[4]` > editar > `[8]` SHA-256 (pega el del fabricante o `C` para calcularlo); `[9]` coincidencia para desinstalar.
**Ver el historial / hacer inventario:** `[8]` > `H` / `I`.
**Actualizar todo cada noche:** `[9]` > `T` > `N` > *UpgradeAll* > diaria > hora.
**Actualizar ITToolBox en los agentes:** `[R]` > `[U]` > PCs > YES (web: marca los PCs > *Actualizar ITToolBox*).
**Encender PCs cada manana:** con el rol Orquestador, `[9]` > `T` > `N` > *Wake* > PCs > diaria > hora.
**Instalar en otros PCs:** `[1]` > marca apps > `R` > equipos (`PC01, PC02` o `@C:\lista.txt`) > YES.
**Anadir una app de GitHub:** `[4]` > `[3]` > `[3]` GitHub release > `propietario/repo|*x64.msi`.
**Cambiar la descripcion de una app:** `[4]` > editar > `[7]` (`-` la vacia); en la web, Catalogo > editar > *Descripcion*; o pideselo a la IA.
**Actualizar todo:** `[3]`; `R` reintenta, `U` sin Administrador, `A` fuerza pendientes, `F` fuerza una por ID.
**Sincronizar con el catalogo compartido:** `[8]` > `[1]` > `1` > revisa la vista previa > `A`, `U`, `P` o `M` > confirma.
**Exportar / importar:** `[8]` > `[2]`.
**Despertar equipos:** `[6]` > marca > `W`. `S` descubre equipos, `G` gestiona.
**Ejecutar un script:** `[5]` > `[1]` (biblioteca) o `[6]` (URL, archivo o pegado); revisa el codigo y escribe YES.

### 5.4 Usar la IA
1. `[A]` > `[2]` configura un proveedor y un modelo. Si no tienes ninguno, `[3]` ofrece instalar Ollama y descargar el modelo.
2. `[1]` y escribe en lenguaje natural: *"instala 7-Zip y VLC"*, *"que apps hay en NETWORK TOOLS"*, *"para que sirve Sysmon"*, *"que app tengo para medir ancho de banda"*, *"despierta el servidor de archivos"*, *"actualiza todo"*.
3. Segun el riesgo, la IA muestra el plan y pide **s/N** (`confirm`) o que escribas **YES** (`danger`).
4. Si te equivocas al escribir un nombre, la IA te propondra las apps mas parecidas y la opcion de buscarlo en winget / Store.
5. Comandos: `/ayuda`, `/nuevo`, `/modelo`, `/proveedor`, `/idioma`, `/estado`, `/salir`.

### 5.5 Usar la interfaz web
1. PowerShell como Administrador > `.\ITToolBox.ps1 -UI`, o menu principal `[W]`.
2. Se abre el navegador con un enlace que lleva una clave de acceso (no lo compartas). Si no se abre, copia el enlace que muestra la consola.
3. Navega con la barra lateral (o `Ctrl+K`). En Instalar / Desinstalar marca apps con un clic y usa la barra de acciones de la seleccion (arriba, bajo la cabecera; igual en todas las paginas). El boton de terminal de la barra superior abre el menu clasico equivalente a la pagina.
4. Las tareas muestran su estado en un panel compacto. Si el programa pregunta algo aparece un dialogo con botones (Confirmar, Si / No, opciones, interruptores o un campo de texto); *Cancelar tarea* la termina y *Detalles* muestra la salida de consola.
5. Ajustes > Apariencia / Comportamiento / Terminal para personalizarla. Ajustes > Inicio del programa = "Abrir la interfaz web" para que arranque siempre asi.
6. Para salir: boton "Detener la interfaz web" (Servicios o Ajustes) o `[Q]` en la consola; vuelves al menu clasico.
7. Desde otro equipo de la LAN: `-Lan` (o Ajustes > Servidor de la interfaz web) y usa el enlace "LAN" que muestra la consola.

### 5.6 Usar NetAgent
0. **Sin IA:** `[7]` > `[1]` (o la pagina NetAgent de la web): elige una accion o un preset (`P1`...), responde a los parametros y listo; ofrece guardar los valores como preset.
1. `[7]` > `[2]` (necesita un Ollama accesible). Si su URL no responde usa la del **proveedor activo del Modo IA** (Ollama, u OpenAI v1 sobre Ollama) y su modelo; si tampoco, pide la URL (`q` sale).
2. Pregunta en lenguaje natural: *"que equipos hay en mi red"*, *"escanea los puertos de 192.168.1.10"*, *"a que AP estoy conectado"*.
3. Para cruzar con tu inventario: `/archivo <ruta>`. Para consolas gestionadas: `/api` y `/api 1` (Meraki, `/meraki` para la clave).
4. `/ayuda` lista los comandos y `/salir` cierra todo.

### 5.7 Servidor HTTP y sincronizacion al inicio
- **Servidor:** `[9]` > `[1]` > carpeta y puerto > `1`. *Arranque automatico* o *Seguir al salir* si lo necesitas; `K` cierra procesos huerfanos.
- **Sincronizacion al inicio:** `[8]` > `[3]`: activala, elige secciones y origen, y modo *Preguntar* (recomendado) o *Auto*.

### 5.8 Solucion de problemas
| Sintoma | Causa probable / solucion |
|---|---|
| "Winget not detected" | Instala *App Installer* de Microsoft Store o deja que el script lo intente |
| "The script ... requires elevation" | Abre PowerShell como Administrador |
| El espanol no aparece / sigue en ingles | Sin acceso a GitHub (o un proxy bloquea raw.githubusercontent.com) o fallo la comprobacion: el programa lo dice y mantiene el ingles. Copia `i18n/es-ES.json` de la misma version en una carpeta `i18n` junto a `ITToolBox.ps1`, o reintenta con `[S]` > `[1]` > `[2]`. Un archivo que no es el de esta version se rechaza (SHA-256) |
| Una app falla con codigo distinto de 0 | `0x8A15002B` / `0x8A150061` = ya instalada; usa `F` para forzar |
| `Script path unavailable` | Ejecuta el archivo desde disco y en carpeta con escritura (no por tuberia/stdin) |
| El sync dice que no es JSON | El enlace no es descargable: comparte el archivo como "Cualquiera con el enlace" |
| El sync rechaza apps de tipo `Apt` | Catalogo creado con 4.13.x (Linux): quita esas apps del JSON |
| "SHA-256 NO COINCIDE" al instalar | El fabricante publico otra version en la misma URL o el archivo fue alterado: verifica el nuevo hash y actualizalo (`[8]`) |
| Al desinstalar una app Download pregunta entre varios programas | Rellena *Uninstall match* con el nombre exacto o el `{ProductCode}` MSI |
| NetAgent no se abre: *NetAgent module not available* | Elige otra version (`[5]` / *Elegir version*). Sin acceso a GitHub (o un proxy bloquea raw.githubusercontent.com / api.github.com): copia `modules/ITToolBox.NetAgent.ps1` de la misma version en una carpeta `modules` junto a `ITToolBox.ps1`. *Integrity check failed*: el archivo no es el de esta version; vuelve a descargarlo de la etiqueta `v<version>` |
| Defender bloquea ITToolBox (p. ej. `VirTool:PowerShell/Revwinrez.A`, `Trojan:Win32/Powbr.A!MTB` "Este script contiene contenido malintencionado") | Falso positivo por WinRM / tareas SYSTEM: anade una exclusion para la carpeta del script (y en los agentes `%ProgramData%\ITToolBox\Agent`, desde 4.32.1 automatica), restaura el archivo desde el Historial de proteccion y, si quieres, envialo como falso positivo a Microsoft (WDSI) |
| PCs remotos: Descubrir no encuentra nada | En cada PC: `[R]` > `[7]` > Preparar (modo agente). Deben estar en tu LAN o en las subredes que escribas; el ambito del agente (por defecto su subred) debe incluir tu IP; si usaste *grupo*, escribe el mismo. |
| Despliegue remoto: "Access denied" | Usuario / contrasena incorrectos o no es administrador alli: usa *otras credenciales* (`DOMINIO\usuario` o `PC\admin`). Fuera de dominio, el agente debe prepararse con la opcion *grupo de trabajo*. |
| Despliegue remoto: "WinRM not reachable" | Activa PowerShell remoting en el destino (`Enable-PSRemoting -Force` o GPO), firewall de WinRM (5985) y que el equipo resuelva por nombre; en workgroup anade el destino a `TrustedHosts` |
| Despliegue remoto: "winget not found on this PC" | Instala App Installer en el destino (o usa apps Download / GitHub) |
| Tarea programada no se ejecuta | Como usuario solo corre con tu sesion iniciada (o creala como SYSTEM); revisa `[9]` > `T` > `L` (log) y que el script siga en la misma ruta |
| App GitHub: "no file matches" | Ajusta el patron (`|*x64.msi`); el error lista los archivos de la ultima version |
| LAN: el navegador avisa del certificado | Es autofirmado: compara el SHA-256 con el que muestra la consola y acepta |
| Tras sincronizar faltan descripciones | El catalogo remoto no las trae: las locales se conservan; las apps nuevas llegan sin ella |
| Certificado HTTPS rechazado | Revisa la huella y fija ese certificado solo si la reconoces (`[8]` > `[1]` > `[5]`) |
| El servidor HTTP no arranca | Puerto ocupado (usa otro o `K` para matar restos) o carpeta inexistente |
| La interfaz web no abre el navegador | Copia el enlace de la consola (con `?t=`) |
| La interfaz web dice "Sesion caducada" / 401 | La interfaz se reinicio (clave nueva): abre el enlace actual de la consola |
| La interfaz web no arranca en el puerto | Otro programa lo usa: prueba sola los siguientes; o fija otro con `-Port` |
| Lanzo otra accion con una tarea en marcha (p. ej. NetAgent minimizado) | Si no tocan lo mismo van en paralelo; si chocan (p. ej. dos instalaciones) sale un aviso con *Ver la tarea*, *Detenerla y continuar* (la cancela y luego ejecuta la nueva) o *Cerrar*; no se envia nada a la tarea en marcha |
| Una tarea de la interfaz web no termina | Pulsa Cancelar: aborta la tarea aunque este preguntando o reintentando |
| Desde otro PC no llega a la interfaz o al servidor HTTP | Red marcada como Publica (la regla es para Dominio / Privado) o firewall de terceros |
| WoL no despierta un equipo | Activa WoL en BIOS/NIC, envia desde la misma LAN o fija la difusion; espera 30-60 s |
| Modo IA: HTTP 400 "cannot unmarshal ... arguments" | Corregido en 4.14.5; si aparece con otro servidor, "Nueva conversacion" |
| NetAgent / IA no responde | Comprueba Ollama / LM Studio (11434 / 1234) y el modelo; `Esc` cancela |
| Claves de IA "perdidas" tras copiar la config a otro PC o usuario | Estan cifradas con DPAPI por usuario; vuelve a introducirlas |

---

## 6. Historial de versiones (resumen)

| Version | Cambios principales |
|---|---|
| **4.40.1** | Correccion web (rechazos "busy" sin error en consola) y baterias de pruebas (API y menus). |
| **4.40.0** | Canales de actualizacion: versiones publicadas (con Release en GitHub) o desarrollo (etiqueta mas nueva sin Release, con aviso de beta). |
| **4.39.1** | Se traduce la linea "Iniciando un proceso aparte" del log de tareas web; el menu del modulo NetAgent avisa si la version cargada es local y aun no esta publicada. |
| **4.39.0** | El codigo fuente es solo ingles: las palabras en espanol que se escriben (si/no, deteccion de intencion, nombres de seccion, comandos de NetAgent) viven en el `vocab` de los paquetes de idioma; los comandos / de NetAgent son en ingles. |
| **4.38.1** | La pregunta de TrustedHosts de la web tambien sale con el servicio WinRM parado (se arranca antes). |
| **4.38.0** | **Actualizar ITToolBox** (consola `[S]` > `[3]`, Ajustes en la web): descarga el `ITToolBox.ps1` de la ultima etiqueta, comprueba `ITToolBox.ps1.sha256`, copia todas las secciones de datos del script actual, guarda una copia en `<carpeta de datos>\backups` y sustituye el archivo; reinicia para usarlo. Orquestador: despues actualiza los agentes desde Remote Box; los equipos Agente lo rechazan. |
| **4.37.3** | Archivos remotos en la web: fuera de un dominio la pagina pregunta si anadir el equipo a TrustedHosts (antes la pregunta salia en la consola del servidor y la conexion fallaba). |
| **4.37.2** | Los textos de NetAgent pasan a su propio paquete (`i18n/es-ES.netagent.json`), que solo se descarga con el programa en espanol y NetAgent en uso; ante cualquier error NetAgent queda en ingles y dice por que. |
| **4.37.1** | Volver a ingles quita los proxies de salida (en ingles no se ejecuta ninguno). |
| **4.37.0** | **Paquetes de idioma:** el programa es solo ingles (sin tablas ni codigo de traduccion en modo ingles; ~310 KB menos). Elegir espanol descarga `i18n/es-ES.json` de la etiqueta Git de la version, comprueba su SHA-256 (fijado en el script) y lo aplica; queda en `<carpeta de datos>\packs`; una carpeta `i18n` junto al script se usa primero. La web lo descarga como tarea y carga el diccionario de `/api/i18n`. |
| **4.36.0** | Modulo NetAgent con el ingles como idioma base (acciones, parametros, presets, paneles, mensajes, ayuda, prompts de la IA), espanol mediante el diccionario es-ES; la pagina web de NetAgent traduce descripciones y presets integrados; los modulos antiguos en espanol tambien se ven en ingles. |
| **4.35.0** | Version del modulo NetAgent: por defecto la ultima publicada (si falta, la etiqueta anterior), consola `[7]` > `[5]` / web *Version del modulo* para elegir una de las 3 ultimas etiquetas; SHA-256 incorporado o publicado, comprobacion de API. |
| **4.34.1** | La pagina web de NetAgent ya no se queda en "Cargando el modulo NetAgent..." (la descarga va en un proceso aparte; el servidor usa ahora la copia local verificada) y tras un fallo se para con Reintentar. Las tareas programadas creadas al ejecutarse como SYSTEM ahora se ejecutan como SYSTEM. |
| **4.34.0** | NetAgent pasa a ser un modulo bajo demanda (`modules/ITToolBox.NetAgent.ps1`): se descarga de la etiqueta de GitHub de la version la primera vez que se usa, se comprueba su SHA-256 y se carga integrado en ITToolBox; los ajustes siguen en el script. |
| **4.33.2** | Actualizacion de agentes sin la prueba previa en el destino (contribuia al falso positivo de Defender `Trojan:Win32/Powbr.A!MTB`); SHA-256, sintaxis, backup y rollback sin cambios. |
| **4.33.1** | Ingles por defecto con la opcion Espanol (Espana) explicita en los menus de idioma; documentacion en ingles (por defecto) y espanol (Espana). |
| **4.33.0** | Retirado 'Ocultar la ventana de PowerShell' (y su codigo P/Invoke y latido). Refresco del estado de la web ~2x mas rapido con catalogos grandes (conteo de categorias en una pasada, etiquetas de riesgo sin pipelines). |
| **4.32.1** | Modo agente: al preparar el PC se anade una exclusion de Microsoft Defender para la carpeta del agente ANTES de copiar el script (se quita al apagar el modo agente); el estado avisa si falta el script del agente (posible cuarentena). |
| **4.32.0** | Remote Box: el orquestador actualiza ITToolBox en los agentes (copia limpia, SHA-256, backup y rollback; consola `[U]`, web, IA `remote_update`, marca de version antigua). Credencial *Manual* (usuario / contrasena al momento) en todas las acciones remotas. Tarea programada Wake on LAN solo con el rol Orquestador. |
| **4.31.2** | Web: las barras de accion de la seleccion (Instalar, Desinstalar, Actualizaciones, Catalogo, Scripts, Wake on LAN, Remote Box) salen UNA sola vez, arriba bajo la cabecera (fija al desplazar), igual en todos los menus. |
| **4.31.1** | Web Instalar / Desinstalar: las acciones de la seleccion (Instalar / Desinstalar, En otros PCs, Anadir a pack, Limpiar) tambien arriba, junto a 'desde un script' y 'Comprobar'. |
| **4.31.0** | Ocultar ventana PS corregido (ventana real + verificacion + latido con URL absoluta). NetAgent: boton Start y proveedor arriba, acciones con titulos legibles, ordenadas y buscables; opciones avanzadas para crear / editar / duplicar / borrar acciones (exportables; la IA las usa por su descripcion o por lo que ejecutan). |
| **4.30.0** | NetAgent sin IA: menu de acciones rapidas numerado (`/rapido`, `Invoke-NetAgent -NoAI`) con parametros guiados y presets propios exportables; pagina web con lista, presets y formulario. Modo IA: `netagent_list` / `netagent_run` / `call_function` (todo el script, con aprobacion). |
| **4.29.0** | Web: interruptor 'Ocultar la ventana de PowerShell' (panel izquierdo, abajo) con latido de la pagina (Web Worker); la ventana vuelve sola si se cierra la web. Remote Box: PCs sin respuesta en rojo 'Sin conexion' (ping / 5985 / 445 / 135), credencial por defecto por PC (`Cred` en known.json; 'Ejecutar con' usa por defecto la del PC), seccion Remote en exportar/importar (PCs + logins sin contrasenas + intervalo; `Merge-FleetImport`). Tareas programadas con opcion SYSTEM (sin sesion). |
| **4.28.0** | NetAgent: panel Wi-Fi claro (`wifi_info`, atajo `wifi` sin IA): AP conectado (SSID, MAC de emision/BSSID, fabricante, banda/canal/MHz, generacion Wi-Fi, barra de senal + dBm, velocidad rx/tx, seguridad con nivel por colores), todos los BSSID del mismo SSID marcando el tuyo (delta de senal, aviso de BSSID mas fuerte en la misma banda, interferencia co-canal) y resto de redes. |
| **4.27.0** | Al cerrar la ventana con la X se detienen los procesos en segundo plano (servidor HTTP salvo 'mantener al salir', Ollama lanzado por ITToolBox, workers de la web); un servidor huerfano se para al siguiente arranque. Menu Agente: parar / iniciar el servicio sin desinstalar (consola [4]/[5], [S]/[T]; web: botones) ademas de desinstalar. El agente es persistente por diseno (tarea de inicio). |
| **4.26.1** | Corrige el modo de inicio Agente: [O] desactivar ya no se reactiva solo y pregunta si apagar tambien WinRM. |
| **4.26.0** | Selector de carpetas remotas (Examinar remoto..., refresco cada N s, crear carpeta) y *Obtener archivos* de PCs remotos (web, consola [G]; `Receive-FleetFiles`). |
| **4.25.0** | Velocidad de la comprobacion de agentes en Remote: web 5 / 10 / 20 s (defecto 10 s), consola [T], IA `remote_check_interval` (3-600 s). |
| **4.24.0** | Remote Box: PCs sin agente en rojo ("Solo WoL - sin agente") con comprobacion en segundo plano cada 60 s (`Test-FleetAgents`, op `fleet.agents`). |
| **4.23.1** | Comprobacion remota: winget localizado en WindowsApps y, si falla, ejecutado como SYSTEM con tarea programada temporal. |
| **4.23.0** | Remote Box: comprobar apps instaladas del catalogo en PCs remotos (`Invoke-FleetInventory`, consola [I], web, IA `remote_inventory`, CSV). |
| **4.22.0** | Lista compartida Wake on LAN <-> Remote Box (altas, descubrimiento, ediciones y borrados en ambos sentidos; `Sync-FleetWol`, `fleet\wol-link.json`). |
| **4.21.2** | Web: indicador de carga (barra superior + aviso con el paso) en llamadas lentas; Remote Box muestra "Cargando". |
| **4.21.1** | Corrige la web atascada en "Loading..." (error JS de 4.21.0); nuevo check `node --check` del JS. |
| **4.21.0** | Transferencias sin limite de tamano (bloques de 1 MB) con barra general y por archivo; editor 5 MB; listado 5000. |
| **4.20.1** | Selector de archivos local (Examinar...) en Enviar / Subir / Descargar. |
| 4.20.0 | **Explorador remoto** de archivos (crear / editar / renombrar / eliminar / subir / descargar), **gestor de credenciales** (DPAPI, asignables a uno o varios PCs) y selector **Ejecutar con** (cuenta actual / otro usuario / guardada / automatica) en todas las acciones remotas. |
| 4.19.0 | **Enviar archivos** a PCs remotos desde el orquestador (consola `[F]`, web, IA `send_files`). |
| 4.18.0 | **Remote Box**: renombrado y en Tools; rol Orquestador / Agente excluyentes; instalacion remota de apps, packs y scripts; energia (encender por WoL, apagar, reiniciar, programado, cancelar); alta automatica en Wake on LAN (MAC por beacon / WinRM / ARP); pagina web redisenada; IA `remote_power`, `orchestrator_mode`, `pcs_to_wol`. |
| 4.17.0 | Modo de inicio **Modo Agente**: activa directamente el modo agente al arrancar y muestra su estado (pantalla de inicio `[4]`, Ajustes, web 1.9.0) |
| 4.16.1 | Interfaz web 1.8.1 sin informacion repetida: la barra lateral muestra programa, version / SO, nombre del equipo y version de PowerShell; la barra superior solo el nombre de la pagina; las paginas ya no repiten su titulo (el Dashboard empieza directamente por su contenido) |
| 4.16.0 | **PCs remotos**: modo **agente** (prepara el PC: WinRM + firewall acotado + tarea SYSTEM oculta que responde al descubrimiento UDP 47820; `-EnableAgent` / `-DisableAgent` sin interfaz) y **orquestador** (descubre los PCs con ITToolBox, lista conocida, instalar / desinstalar / actualizar todo, probar conexion); ayuda WinRM (servicio cliente, TrustedHosts, causas probables); menu `[R]`, web 1.8.0 (pagina *PCs remotos*), IA `discover_pcs` / `agent_mode` / `deploy_apps` con `UpdateAll` |
| 4.15.1 | Repositorio con `src/` por modulos, pruebas Pester y **CI en GitHub Actions** (Windows, PowerShell 7 y 5.1: build, Pester, verificacion de cada ID de winget del catalogo de ejemplo, `-UISelfTest`); corregido el autotest de la interfaz web en 5.1; catalogo de ejemplo sin UltraVNC |
| 4.15.0 | Tipo **GitHub** (ultima version, verificada con el digest); descripcion automatica desde winget; importar `winget export`; **historial**, **inventario** CSV/HTML, **tareas programadas** (`-RunTask`) y **despliegue remoto por WinRM**; interfaz web 1.7.0 con **HTTPS en LAN** |
| 4.14.14 | Winget con `--exact` (y `--source msstore` en apps Store); desinstalacion de apps Download sin adivinar (campo `UninstallMatch`, pregunta si hay varias); verificacion **SHA-256** de instaladores Download y sus requisitos |
| 4.14.13 | **Progreso y estado** en todo lo largo: arranque en 6 pasos con barra (sin pausa fija, idioma primero), instalar / desinstalar con `[i/N]` y barra, actualizar, consultas winget, descargas, barridos ping, herramientas de NetAgent y espera de la IA con indicador y tiempo; interfaz web 1.6.2 con barras en el panel de tarea y aviso de tareas silenciosas |
| 4.14.12 | **Descripcion de cada app** (que hace / para que sirve): en el bloque APPSCONFIG y el JSON (`Description`), visible en modo Verbose (listas, detalle, editar `[7]`, alta), en la interfaz web 1.6.1 (mosaicos, tabla, tooltip, formulario, busqueda) y en el Modo IA (`list_apps`, `app_info`, `add_app`, `edit_app`, regla 15); el sync no borra descripciones locales |
| 4.14.11 | Interfaz web 1.6.0: **tareas en paralelo** en procesos aparte salvo conflicto de recursos; escritura del script protegida entre procesos y recarga de datos; varios paneles de tarea con lista y avisos |
| 4.14.10 | Interfaz web: otra accion con una tarea en marcha ya no se mezcla con ella; aviso con Ver la tarea / Detenerla y continuar / Cerrar |
| 4.14.9 | **Exportar / importar los ajustes de la app** (interfaz web, proveedores y ajustes de IA, NetAgent, sync, servidor HTTP, categorias vacias) en consola, web y acciones de IA; claves API opcionales; importacion con eleccion de grupos y confirmacion |
| 4.14.8 | NetAgent con modelos pequenos: las acciones escritas como texto se ejecutan de verdad (o se pide de nuevo la llamada); solo se envian las acciones relacionadas con la peticion; regla mas clara en el prompt |
| 4.14.7 | Interfaz web 1.5.0: gestor nativo de **proveedores y modelos de IA** (Modo IA, Ajustes, NetAgent) con modelo elegido de la lista del servidor; tarjeta *Modelo de NetAgent*; el chat web ya no abre pantallas clasicas de configuracion |
| 4.14.6 | Interfaz web 1.4.0, **todo es interfaz**: confirmaciones, menus y preguntas como dialogos con botones, interruptores y listas en vez de texto de consola; estado compacto de tareas con la consola en *Detalles* |
| 4.14.5 | Modo IA: corregido HTTP 400 "cannot unmarshal ... tool_calls.function.arguments" con proveedores OpenAI v1 (Ollama /v1): las respuestas de texto del historial se enviaban con una llamada a herramienta vacia; reintento automatico sin el historial de herramientas si un servidor lo rechaza. NetAgent usa el proveedor activo del Modo IA cuando su URL no responde |
| 4.14.4 | **Nueva categoria vacia** (consola `[4]` > `C` > `N`, interfaz web, accion IA `add_category`; Modulo 2b `CategoriesConfig`). **Pantalla de inicio** solo con UI Mode / Verbose Mode / AI Mode (ENTER = UI); Ajustes > Modo de inicio con los mismos nombres |
| 4.14.3 | **Solo Windows:** se elimina la capa Linux de 4.13.x (lanzador bash, tipo `Apt`, apt/dpkg/.deb, ramas Linux de WoL, NetAgent, IA y servidor HTTP); vuelve `#Requires -RunAsAdministrator`, DPAPI y `%LOCALAPPDATA%\ITToolBox` (mismas rutas: los datos existentes siguen valiendo). **Menu de consola reorganizado** por areas (Software / Herramientas / Sistema / Interfaces) igual que la interfaz web, sin opciones duplicadas: nuevo menu Datos y sync, NetAgent propio, Catalogo solo con apps / categorias / packs, Ajustes con idioma y modo de inicio. Interfaz web 1.3.0 sin partes de Linux |
| 4.14.2 | Cancelar tareas fiable: tras pulsar Cancelar solo se responde lo que sale de la pantalla ('q', '/salir', 'V', ENTER=volver); cualquier otra pregunta aborta la tarea al instante y libera la cola (p.ej. NetAgent sin Ollama ya no bloquea Actualizaciones) |
| 4.14.1 | Menu lateral reorganizado: Modo IA tras Inicio, pagina **Desinstalar** propia, pagina **NetAgent**, Acciones oculta, boton de menu clasico en cada pagina (sin duplicados) |
| 4.14.0 | **Interfaz web integrada** (Modulo 15b, `-UI`, modo de arranque UI): todas las areas del programa, autogenerada, tareas con terminal y preguntas en el navegador, configurable, segura (localhost, clave + cookie, CSP). **Servidor HTTP nativo sin Python.** Autotest `-UISelfTest`. Los scripts remotos / de biblioteca muestran su salida y devuelven su resultado real |
| 4.13.0 - 4.13.1 | Soporte Linux (Debian/Ubuntu) y archivo poliglota bash + PowerShell. **Retirado en 4.14.3** |
| 4.12.24 | RESTABLECER DE FABRICA (`[X]` + accion IA); origen integrado = enlace de Google Drive; las versiones se entregan LIMPIAS |
| 4.12.23 | Sync [4]: "restablecer origen" apunta a este PC (servidor HTTP local) |
| 4.12.22 | Sync: enlaces de Google Drive, OneDrive / SharePoint, Dropbox y GitHub se convierten solos a descarga directa |
| 4.12.21 | IA: nombres mal escritos -> "no encontrada" + coincidencias aproximadas + opcion de buscar |
| 4.12.20 | Documentacion del script al dia; textos de menu corregidos; este documento |
| 4.11.x - 4.12.19 | Asistente IA (14e); servicios, exportar/importar unificado y menus reorganizados (14f); idioma y modo de arranque |
| 4.11.0 | NetAgent (14d): agente de red en lenguaje natural con Ollama |
| 4.10.0 | Renombrado AppManager -> ITToolBox (formato `ITToolBoxDB`; sigue aceptando `AppManagerDB`) |
| 4.9.x | Wake on LAN en vivo, escaneo de red, IP por dispositivo; sync al inicio con servidor local |
| 4.8.0 | Ajustes: sincronizacion al inicio (Preguntar / Auto) |
| 4.7.0 | Ejecucion de `.ps1` desde el servidor HTTP local |
| 4.6.x | Wake on LAN (14c); servidor HTTP local persistente |
| 4.5.x | Biblioteca de scripts (14b); .msi / .msix silenciosos; actualizar con segunda pasada |
| 4.4.x | Sync de catalogo remoto (14); certificados fijados; correcciones de persistencia e inyeccion; sin copias .bak |

> Detalle completo por version: bloque `CHANGELOG` en la cabecera del script.
