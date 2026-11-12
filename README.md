# ITToolBox

Caja de herramientas para administradores de sistemas **Windows** en **un único archivo PowerShell** (`ITToolBox.ps1`), sin instalación ni dependencias. Gestiona el software de uno o varios PCs, lo sincroniza desde un catálogo compartido y se puede usar desde la consola, desde una **interfaz web integrada** o en **lenguaje natural** con una IA local.

**Versión actual:** 4.15.0 · [Documentación completa](docs/Documentacion.md) · [Changelog](CHANGELOG.md)

## Características

- **Software:** instalar, desinstalar y actualizar apps (winget, MS Store, instaladores `.exe`/`.msi`/`.msix` y scripts remotos), por selección, categoría o pack; requisitos previos encadenados; verificacion SHA-256 de instaladores.
- **Catálogo:** apps (con descripción de qué hace cada una), categorías (también vacías) y packs guardados dentro del propio script; búsqueda en winget, plantillas de instalación silenciosa.
- **Administración:** historial auditable, informe de inventario (CSV/HTML), tareas programadas y despliegue remoto por WinRM; apps desde la última release de GitHub.
- **Sync:** catálogo `AppsDB.json` compartido (URL, Nextcloud, Google Drive, OneDrive, Dropbox, GitHub, carpeta o servidor HTTP propio) con vista previa antes de aplicar.
- **Exportar / importar:** apps, packs, scripts, Wake on LAN y **ajustes de la app** (interfaz web, proveedores IA, NetAgent, sync, servidor HTTP).
- **Herramientas:** biblioteca de scripts PowerShell, Wake on LAN con escaneo de red, **NetAgent** (agente de red con IA: ping, descubrimiento, nmap, Wi-Fi, DNS...).
- **Modo IA:** controla la aplicación hablando (Ollama, LM Studio o cualquier servidor compatible OpenAI, local o en la LAN). Solo ejecuta acciones registradas, con confirmación según el riesgo.
- **Interfaz web** (`-UI`): todo el programa en el navegador, con diálogos nativos, **barras de progreso**, **tareas en paralelo** (procesos aparte salvo conflicto), temas y ajustes. Sin instalar nada (.NET HttpListener).
- **Seguridad:** el código remoto se revisa y aprueba, certificados fijados por huella SHA-256, claves de API cifradas con DPAPI, la interfaz web solo escucha en localhost con clave de acceso.

## Requisitos

- Windows 10 / 11
- Windows PowerShell 5.1 o PowerShell 7+
- Ejecutar como **Administrador**
- winget (si falta, el script intenta instalarlo)
- Opcional: Ollama / LM Studio para el Modo IA y NetAgent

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
| `docs/Documentacion.md` | Brochure, características, especificaciones técnicas, manual de usuario y solución de problemas |
| `CHANGELOG.md` | Historial detallado de versiones |
