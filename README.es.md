# ITToolBox

Caja de herramientas para administradores de sistemas **Windows** en **un único archivo PowerShell** (`ITToolBox.ps1`), sin instalación ni dependencias. Gestiona el software de uno o varios PCs, lo sincroniza desde un catálogo compartido y se puede usar desde la consola, desde una **interfaz web integrada** o en **lenguaje natural** con una IA local.

**Idioma:** [English](README.md) · Español (España)

**Versión actual:** 4.40.0 · [Documentación completa](docs/Documentacion.md) ([EN](docs/Documentation.md)) · [Changelog](CHANGELOG.md)

## Características

- **Software:** instalar, desinstalar y actualizar apps (winget, MS Store, instaladores `.exe`/`.msi`/`.msix` y scripts remotos), por selección, categoría o pack; requisitos previos encadenados; verificacion SHA-256 de instaladores.
- **Catálogo:** apps (con descripción de qué hace cada una), categorías (también vacías) y packs guardados dentro del propio script; búsqueda en winget, plantillas de instalación silenciosa.
- **Administración:** historial auditable, informe de inventario (CSV/HTML), tareas programadas (como usuario o SYSTEM; actualizar todo, sync, inventario, Wake on LAN) y despliegue remoto por WinRM; apps desde la última release de GitHub.
- **Remote Box (4.18):** un PC es *Orquestador* o *Agente* (excluyentes). El *agente* se deja listo para recibir órdenes (WinRM + firewall acotado + tarea oculta que responde al descubrimiento); el *orquestador* descubre los PCs, instala apps / packs / scripts, envía archivos, explora y modifica sus carpetas (explorador remoto), obtiene archivos, comprueba las apps instaladas, guarda credenciales por PC (DPAPI) o usa usuario / contraseña manual al momento, controla la energía (encender por Wake on LAN, apagar, reiniciar, programar, cancelar), los añade a Wake on LAN con la MAC detectada y **actualiza ITToolBox en los agentes** (copia limpia verificada con SHA-256, backup y rollback). Menú `[R]`, página web *Remote Box* (Tools), `-EnableAgent` para despliegue masivo.
- **Autoactualización:** Ajustes > *Actualizar ITToolBox* descarga la última versión publicada, verifica su SHA-256 y sustituye el script conservando tu catálogo y ajustes (con copia de seguridad).
- **Sync:** catálogo `AppsDB.json` compartido (URL, Nextcloud, Google Drive, OneDrive, Dropbox, GitHub, carpeta o servidor HTTP propio) con vista previa antes de aplicar.
- **Exportar / importar:** apps, packs, scripts, Wake on LAN y **ajustes de la app** (interfaz web, proveedores IA, NetAgent, sync, servidor HTTP).
- **Herramientas:** biblioteca de scripts PowerShell, Wake on LAN con escaneo de red, **NetAgent** (herramientas de red con o sin IA: ping, descubrimiento, nmap, Wi-Fi, DNS...; presets y acciones propias editables).
- **Modo IA:** controla la aplicación hablando (Ollama, LM Studio o cualquier servidor compatible OpenAI, local o en la LAN). Solo ejecuta acciones registradas, con confirmación según el riesgo.
- **Interfaz web** (`-UI`): todo el programa en el navegador, con diálogos nativos, **barras de progreso**, **tareas en paralelo** (procesos aparte salvo conflicto), temas y ajustes. Sin instalar nada (.NET HttpListener).
- **Seguridad:** el código remoto se revisa y aprueba, certificados fijados por huella SHA-256, claves de API cifradas con DPAPI, la interfaz web solo escucha en localhost con clave de acceso.

## Requisitos

- Windows 10 / 11
- Windows PowerShell 5.1 o PowerShell 7+
- Ejecutar como **Administrador**
- winget (si falta, el script intenta instalarlo)
- Opcional: Ollama / LM Studio para el Modo IA y el chat de NetAgent

> **Microsoft Defender** puede marcar el script como falso positivo (p. ej. `VirTool:PowerShell/Revwinrez.A`, `Trojan:Win32/Powbr.A!MTB`, por WinRM y tareas SYSTEM). Añade una exclusión para su carpeta; en los agentes se crea sola desde 4.32.1. Ver *Solución de problemas* en la documentación.

## Uso rápido

```powershell
# PowerShell como Administrador, en una carpeta con permiso de escritura
Set-ExecutionPolicy Bypass -Scope Process
.\ITToolBox.ps1            # pantalla de inicio: UI Mode / Verbose Mode / AI Mode
.\ITToolBox.ps1 -UI        # abre directamente la interfaz web
```

Opciones de la interfaz web: `-Port <n>`, `-Lan` (accesible desde la red local), `-NoBrowser`. Autotest: `.\ITToolBox.ps1 -UISelfTest`.

> El script **se reescribe a sí mismo** para guardar apps, packs, scripts y ajustes: guárdalo en una carpeta con escritura y no muevas los marcadores `# <<NOMBRE_START>>` / `# <<NOMBRE_END>>`. La versión publicada va **limpia de datos**: sincroniza o importa tu catálogo al empezar.

## Estructura del repositorio

| Archivo | Contenido |
|---|---|
| `ITToolBox.ps1` | El programa completo (un solo archivo, ASCII puro) |
| `modules/ITToolBox.NetAgent.ps1` (+ `.sha256`) | Módulo NetAgent, se descarga bajo demanda (con comprobación SHA-256) de la última etiqueta de versión publicada, o de la versión elegida en NetAgent; cópialo a una carpeta `modules` junto al script para usarlo sin conexión |
| `ITToolBox.ps1.sha256` | Suma de comprobación del script, usada por *Actualizar ITToolBox* |
| `i18n/es-ES.json` | Paquete de idioma español (España) (textos de consola y web), se descarga al elegir español (con comprobación SHA-256) de la etiqueta de la versión en uso; cópialo a una carpeta `i18n` junto al script para usarlo sin conexión (incluye el `vocab`: las palabras en español que el programa entiende al escribir) |
| `i18n/es-ES.netagent.json` | Textos en español del módulo NetAgent: solo se descargan si el programa está en español y se usa NetAgent (mismas comprobaciones); si no, NetAgent sale en inglés |
| `docs/Documentacion.md` / `docs/Documentation.md` | Brochure, características, especificaciones técnicas, manual de usuario y solución de problemas (español / inglés) |
| `CHANGELOG.md` | Historial detallado de versiones |

## Desarrollo

- **`ITToolBox.ps1`** es el artefacto que se distribuye (un solo archivo que se reescribe a sí mismo).
- **`src/`** es la misma fuente partida por módulos (`00-header.ps1`, `01-module-1-...`, ...), para revisar y comparar cambios con comodidad.
  - Tras cambiar `ITToolBox.ps1`: `./tools/split.ps1` regenera `src/`.
  - Tras cambiar `src/`: `./tools/build.ps1` regenera `ITToolBox.ps1` (comprueba que parsea); `./tools/build.ps1 -Check` verifica que coinciden byte a byte.
  - **`modules/netagent/`** es la fuente de NetAgent: `./tools/build.ps1` genera `modules/ITToolBox.NetAgent.ps1` y escribe su SHA-256 en `src/` (`$script:NA_ModuleSha256`). Cada versión se publica con una etiqueta `v<versión>`, que es de donde el script descarga el módulo.
- **`tests/`**: `tests/Invoke-Checks.ps1` (checks rápidos sin Pester, también en Linux pwsh) y pruebas Pester 5 (`Invoke-Pester ./tests`): parseo, ASCII puro, entrega limpia, versiones coherentes, `src/` = script, ida y vuelta de datos / JSON / sync, ayudas de progreso, autotest de IA y, en Windows, winget (con `ITB_CATALOG_CHECK=1` verifica cada ID del catálogo).
- **Las pruebas se hacen en local** antes de cada version (`tests/Invoke-Checks.ps1`, Pester). El workflow de GitHub Actions (`windows-latest`, PowerShell 7 y 5.1) esta desactivado; se puede lanzar a mano.
- **Documentación:** el inglés es el idioma por defecto; cada cambio se documenta en `docs/Documentation.md` y `docs/Documentacion.md` (y en ambos README).
- **`catalog/ITToolBox_SysAdmin_Apps.json`**: catálogo de ejemplo para administradores de sistemas y redes (importable / sincronizable).
