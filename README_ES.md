# FluxMarkdown

<p align="center">
  <em>Hermosas previsualizaciones de Markdown en QuickLook de macOS Finder</em><br>
  Mermaid • MathJax y Typst • GFM • TOC • Gráficos • TSV • Exportar
</p>

<p align="center">
  <a href="https://github.com/xykong/flux-markdown/stargazers">
    <img src="https://img.shields.io/github/stars/xykong/flux-markdown?style=social" alt="Estrellas en GitHub">
  </a>
  <a href="https://github.com/xykong/flux-markdown/releases">
    <img src="https://img.shields.io/github/v/release/xykong/flux-markdown?style=flat-square" alt="Última versión">
  </a>
  <a href="https://github.com/xykong/flux-markdown/releases">
    <img src="https://img.shields.io/github/downloads/xykong/flux-markdown/total?style=flat-square" alt="Descargas">
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/github/license/xykong/flux-markdown?style=flat-square" alt="Licencia">
  </a>
</p>

<p align="center">
  <a href="README.md">English</a> •
  <a href="README_ES.md">Español</a> •
  <a href="README_ZH.md">中文文档</a> •
  <a href="#-instalación-rápida-30-segundos">Instalación</a> •
  <a href="#-solución-de-problemas">Solución de problemas</a>
</p>

## Privacidad y actividad de red

El renderizado de Markdown utiliza recursos locales incluidos en la aplicación. La aplicación también busca actualizaciones y, de forma predeterminada, envía estadísticas de uso seudónimas. Puedes desactivar **Share Usage Statistics** en Ajustes, tanto para la aplicación como para Quick Look. Las estadísticas no incluyen nombres, rutas ni contenido de documentos. Consulta el [aviso de privacidad](docs/PRIVACY.md) para conocer los datos recopilados, el tratamiento de ubicación basado en IP, la retención y cómo desactivarlo.

---

## ✨ Demo

![Demo de FluxMarkdown](docs/assets/demo.gif)

<p align="center">
  <strong>Presiona <code>Space</code> (Espacio) en Finder → Previsualización instantánea con diagramas, matemáticas y más.</strong>
</p>

<p align="center">
  <em>👋 Si FluxMarkdown te ayuda, ¡considera darle una</em>
  <a href="https://github.com/xykong/flux-markdown/stargazers">⭐ estrella en GitHub</a>!
</p>

---

## 🚀 Instalación rápida (30 segundos)

### Homebrew (Recomendado)

```bash
brew install --cask xykong/tap/flux-markdown
```

Si Homebrew indica que `xykong/tap` no es de confianza, es una advertencia de confianza para taps de terceros, no un fallo de instalacion de FluxMarkdown. Es preferible confiar solo en este cask:

```bash
brew trust --cask xykong/tap/flux-markdown
brew install --cask xykong/tap/flux-markdown
```

Consulta [Tap Trust](https://docs.brew.sh/Tap-Trust) para el modelo de seguridad de Homebrew.

### Manual (DMG)

1. Descarga el archivo `FluxMarkdown.dmg` más reciente desde [Releases](https://github.com/xykong/flux-markdown/releases)
2. Abre el DMG
3. Arrastra **FluxMarkdown.app** a **Aplicaciones**

---

## 💡 ¿Por qué FluxMarkdown?

| Característica | Descripción |
|---------|-------------|
| 📊 **Diagramas Mermaid** | Diagramas de arquitectura, flujo y secuencia con zoom por diagrama y exportación PNG/SVG |
| 🧮 **MathJax 4 y Typst** | Expresiones LaTeX en línea y en bloque, MathML, referencias de ecuaciones y bloques Typst |
| 📝 **Soporte GFM** | Tablas, listas de tareas, tachado, notas al pie y alertas de GitHub |
| 🎨 **Resaltado de código** | Resaltado de sintaxis para más de 40 lenguajes con números de línea y copia rápida |
| 📊 **Gráficos y diagramas** | Soporte para Vega, Vega-Lite y Graphviz (DOT) |
| 📑 **TOC y navegación** | Tabla de contenidos interactiva, historial atrás/adelante y restauración semántica |
| 📄 **Metadatos YAML** | Analiza automáticamente el frontmatter en una tabla limpia |
| 📤 **Exportar** | PDF multipágina (`Cmd+Shift+P`), HTML independiente (`Cmd+Shift+E`) y CLI `--export-pdf` |
| 🔍 **Zoom, Follow y copia** | `Cmd +/-/0`, `Cmd+scroll`, gestos de pellizco, Follow Changes en QuickLook y copia en Markdown/texto plano/enriquecido |
| 🌓 **Temas e idiomas** | Modos claro, oscuro y del sistema en 6 idiomas (EN, DE, FR, ES, 中文, العربية con RTL) |
| 📂 **Formatos de archivo** | Soporta `.md`, `.mdx`, `.rmd`, `.qmd`, `.mdoc`, `.mdc`, `.mmd`, `.livemd`, `.mkd`, `.mkdn`, `.mkdown`, `.mdwn`, `.mdown`, `.markdown` y previsualización de tablas `.tsv` de solo lectura |

---

## ⚙️ Configuración (Cmd+,)

FluxMarkdown incluye una ventana de Configuración dedicada para personalizar tu experiencia:

- **General**: Controla si los documentos abiertos anteriormente se vuelven a abrir al iniciar.
- **Apariencia**: Cambia entre los temas Claro, Oscuro o del Sistema, posición del panel TOC (izquierda/derecha), idioma de interfaz (6 idiomas), estadísticas de uso y recordatorios.
- **Renderizado**: Activa o desactiva Mermaid, fórmulas matemáticas, Emojis, Typst, colapso de citas, números de línea, botones de copia y formato de copia predeterminado (Texto enriquecido / Código Markdown / Texto sin formato).
- **Editor**: Ajusta el tamaño de fuente en la app y en el panel de Finder, y elige el tema de resaltado de código (Predeterminado, GitHub, Monokai, Atom One Dark).

---

## ⌨️ Atajos de teclado

| Atajo | Acción |
|----------|--------|
| `Space` | Abrir previsualización QuickLook (Finder) |
| `Cmd` + `F` | Buscar en el documento (app; botón de búsqueda en QuickLook) |
| `Cmd` + `Shift` + `M` | Alternar Vista Previa / Código Fuente (por ventana) |
| `Cmd` + `R` | Recargar archivo desde disco |
| `Cmd` + `[` / `]` | Navegar Atrás / Adelante en el historial de lectura |
| `Ctrl` + `Tab` / `Ctrl` + `Shift` + `Tab` | Alternar pestañas abiertas por orden de uso más reciente (`Esc` cancela; configurable en Configuración → General) |
| `Cmd` + `Shift` + `[` / `]` | Mostrar pestaña Anterior / Siguiente en el orden de la barra de pestañas (conserva atajos personalizados de macOS) |
| `Cmd` + `+` / `-` / `0` | Zoom in / out / reset |
| `Cmd` + `Opt` + `C` | Copiar ruta del documento |
| `Cmd` + `Shift` + `E` | Exportar como HTML |
| `Cmd` + `Shift` + `P` | Exportar como PDF |
| `Cmd` + `,` | Abrir Configuración |

---

## 🛠️ Solución de problemas

<details>
<summary><strong>"La aplicación está dañada" / "Desarrollador no identificado"</strong></summary>

Ejecuta esto en la Terminal:
```bash
xattr -cr "/Applications/FluxMarkdown.app"
```
</details>

<details>
<summary><strong>QuickLook no muestra actualizaciones</strong></summary>

Reinicia la caché de QuickLook:
```bash
qlmanage -r
```
</details>

<details>
<summary><strong>La previsualización no funciona en absoluto</strong></summary>

1. Verifica si la aplicación está en `/Applications/`
2. Intenta reiniciar Finder: `killall Finder`
3. Comprueba `pluginkit -m -v` para extensiones de QuickLook activas
</details>

**📚 Más ayuda:** Consulta [`docs/user/TROUBLESHOOTING.md`](docs/user/TROUBLESHOOTING.md) y [`docs/user/AUTO_UPDATE.md`](docs/user/AUTO_UPDATE.md)

**📖 Índice de documentación:** [`docs/README.md`](docs/README.md)

---

## Comparación (Plugins de Markdown para QuickLook)

| Característica | FluxMarkdown | [QLMarkdown](https://github.com/sbarex/QLMarkdown) | [qlmarkdown](https://github.com/whomwah/qlmarkdown) | [PreviewMarkdown](https://github.com/smittytone/PreviewMarkdown) |
| --- | --- | --- | --- | --- |
| Instalación | brew cask / DMG | brew cask / DMG | manual | App Store / DMG |
| Mermaid | Sí | Sí ([ref](https://github.com/sbarex/QLMarkdown/blob/main/README.md#mermaid-diagrams)) | No mencionado | No mencionado |
| KaTeX / Math | Sí | Sí ([ref](https://github.com/sbarex/QLMarkdown/blob/main/README.md#mathematical-expressions)) | No mencionado | No mencionado |
| GFM / Alertas | Sí | Sí (cmark-gfm; [ref](https://github.com/sbarex/QLMarkdown/releases/tag/1.0.18)) | Parcial (Discount; [ref](https://github.com/whomwah/qlmarkdown#introduction)) | No mencionado |
| Panel TOC | Sí | No mencionado | No | No mencionado |
| Gráficos (Vega/DOT) | Sí | No mencionado | No | No |
| Exportar (PDF/HTML) | Sí | No | No | No |
| YAML Frontmatter | Sí | Sí | No | No |
| Temas | Claro/Oscuro/Sistema | Basado en CSS ([ref](https://github.com/sbarex/QLMarkdown/blob/main/README.md#extensions)) | No mencionado | Controles básicos ([ref](https://github.com/smittytone/PreviewMarkdown#adjusting-the-preview)) |
| Zoom | Sí | No mencionado | No | No mencionado |
| Restaurar scroll | Sí | No mencionado | No | No mencionado |

> Notas:
> - Las entradas se basan en los README/notas de lanzamiento públicos en los enlaces citados.
> - Si una característica no se menciona en las fuentes, la marcamos como "No mencionado".

---

## Construir desde el código fuente

```bash
git clone https://github.com/xykong/flux-markdown.git
cd flux-markdown
make install
```

## 📄 Licencia

**FluxMarkdown tiene licencia dual:**

### Licencia de código abierto: GPL-3.0
- ✅ **Gratis** para uso personal, educativo y de código abierto
- ✅ Cualquier modificación también debe ser de código abierto bajo GPL-3.0
- 📜 Ver [`LICENSE`](LICENSE) para los términos completos

### Licencia comercial
- 💼 Requerida para productos **propietarios** o de código cerrado
- 💼 Permite la distribución sin necesidad de liberar el código fuente de tus modificaciones
- 📧 Contacto: **xy.kong@gmail.com** para consultas de licenciamiento
- 📜 Ver [`LICENSE.COMMERCIAL`](LICENSE.COMMERCIAL) para detalles

**¿Por qué licencia dual?** Esto asegura que FluxMarkdown permanezca libre y abierto para la comunidad, mientras permite el uso comercial sin obligaciones GPL para quienes lo necesiten.

---

<p align="center">
  <sub>Inspirado y parcialmente basado en <a href="https://github.com/shd101wyy/markdown-preview-enhanced">markdown-preview-enhanced</a></sub>
</p>
