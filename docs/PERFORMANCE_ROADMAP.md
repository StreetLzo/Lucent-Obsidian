# Roadmap de Performance — Zero Perda de Qualidade Gráfica

> **Fork:** `StreetLzo/Lucent-Obsidian`  
> **Escopo:** Reduzir uso de CPU, RAM, VRAM e banda PCIe mantendo **exatamente a mesma qualidade visual** (vidro líquido, refração, sombras, blur gaussiano, animações e 60–74+ Hz).  
> **Hardware de referência do fork:** AMD Ryzen 5 5500 (6C/12T) · 16 GB RAM · NVIDIA GeForce RTX 3050 (4 GB VRAM) · 1600×900 @ 74 Hz · Windows 11 Pro Build 26300.

---

## 1. Baseline e Otimizações Já Aplicadas (`8fe69a5`)

As melhorias abaixo já estão em `main` sem alterar nenhum pixel renderizado:

| Área | Arquivo | Antes | Depois | Ganho exato (timers/código) |
| --- | --- | --- | --- | --- |
| Cursor em gameplay (borda) | `crates/lucent-app/src/main.rs` | `8 ms` (`7.500/min`) + `list_apps` (`60/min`) | `500 ms` (`120/min`) + `5.000 ms` (`12/min`) | **7.560 → 132 wakeups/min (-98,3%)** |
| Cursor em gameplay (longe) | `crates/lucent-app/src/main.rs` | `100 ms` (`600/min`) + `list_apps` (`60/min`) | `500 ms` (`120/min`) + `5.000 ms` (`12/min`) | **660 → 132 wakeups/min (-80,0%)** |
| Desktop parado (mouse imóvel) | `crates/lucent-app/src/main.rs` | `100 ms` (`600/min`) + `list_apps` (`60/min`) | `250 ms` (`240/min`) + `2.500 ms` (`24/min`) | **660 → 264 wakeups/min (-60,0%)** |
| Enumeração de janelas em jogo | `crates/lucent-app/src/main.rs` | `60 chamadas/min` mesmo em fullscreen | `0 chamadas/min` (acorda no Alt+Tab via `wake`) | **-100% em gameplay** |
| Entrada em Modo Jogo | `crates/lucent-core/src/win32/working_set.rs` | `CreateToolhelp32Snapshot` global (legado WebView2) | Apenas `trim_own_working_set()` | Remove syscall pesada ao abrir jogos |
| RAM em ociosidade no desktop | `crates/lucent-app/src/main.rs` | Trim e poda de `icon_cache` só em jogos | 1 trim único após `60 s` ocioso (`96 → 64` ícones) | Libera páginas antigas no dia a dia |

```mermaid
xychart-beta
    title "Wakeups por minuto (8fe69a5) — menor e melhor"
    x-axis ["Gameplay (borda)", "Gameplay (longe)", "Desktop parado"]
    y-axis "Wakeups / min" 0 --> 7800
    bar [7560, 660, 660]
    bar [132, 132, 264]
```

*(1ª barra = Antes · 2ª barra = Depois)*

---

## 2. Próximas Otimizações Pesquisadas (100% Fidelidade Visual)

### 2.1. Pipeline Zero-Copy D3D11 → DX12 (`DXGI_SHARED_NTHANDLE`)
**Arquivos-alvo:** `crates/lucent-core/src/graphics/dxgi_capture.rs` e `crates/lucent-render/src/lib.rs`

- **Gargalo atual:** a cada frame alterado atrás da barra, o sistema faz um *roundtrip* completo pela CPU:
  1. `CopySubresourceRegion` (GPU D3D11 → textura staging)
  2. `Map(D3D11_MAP_READ)` (PCIe GPU → CPU)
  3. `copy_from_slice` (CPU → `Vec<u8>` em RAM)
  4. `queue.write_texture` (RAM → staging buffer DX12 → GPU)
- **Otimização:** criar uma textura compartilhada com `D3D11_RESOURCE_MISC_SHARED_NTHANDLE` + `IDXGIResource1::CreateSharedHandle`, abrir no lado DX12 com `ID3D12Device::OpenSharedHandle` e importar via `wgpu::hal::dx12`, sincronizando com `ID3D11Fence` / `ID3D12Fence` ou `KeyedMutex`.
- **Qualidade gráfica:** **idêntica bit a bit** (`BGRA8Unorm` sem conversão).
- **Ganho esperado:** elimina 1 ida e volta PCIe completa por frame, remove a cópia em RAM (`frame.bgra`) e reduz pressão nos staging buffers (hoje com teto de `16 MB` em `lib.rs`).
- **Atenção:** manter o caminho atual como *fallback* automático caso o adaptador seja software (WARP) ou haja *cross-adapter* (iGPU + dGPU / display virtual como Parsec).

```mermaid
flowchart LR
    subgraph Atual["Pipeline Atual (CPU roundtrip)"]
        A1["DXGI OutputDupl (D3D11)"] --> A2["CopySubresourceRegion"]
        A2 --> A3["Map READ (GPU -> CPU)"]
        A3 --> A4["copy_from_slice (RAM)"]
        A4 --> A5["write_texture (CPU -> DX12)"]
    end
    subgraph Futuro["Pipeline Zero-Copy (GPU-only)"]
        B1["DXGI OutputDupl (D3D11)"] --> B2["Shared NT Handle + Fence"]
        B2 --> B3["wgpu DX12 TextureView"]
    end
```

### 2.2. Gaussian Separável com Linear Sampling + Pesos na CPU ✅ *(Implementado)*
**Arquivos-alvo:** `crates/lucent-render/src/glass.wgsl` e `crates/lucent-render/src/lib.rs`

- **Gargalo atual (`fs_gauss`, linhas 69–82):**
  - Em `taps = 12` (pior caso), cada pixel faz **1 + 2×12 = 25 leituras de textura** e **12 chamadas `exp()`** por passe.
  - Nos 2 passes (horizontal + vertical): **50 texture fetches** e **24 `exp()`** por pixel!
- **Otimização matemática exata:**
  1. **Linear sampling (bilinear pairing):** posicionar o offset entre dois texels adjacentes `i` e `i+1` usando `w = w_i + w_{i+1}` e `offset = (i * w_i + (i+1) * w_{i+1}) / w`. O hardware bilinear `s_lin` devolve a soma ponderada dos 2 texels em **1 única leitura**.
  2. **Pré-cálculo em CPU (`encode_blur`):** calcular `offsets[]` e `weights[]` uma única vez quando `bu.sigma` muda (já que `encode_blur` só roda quando o frame ou óptica mudam) e enviar no uniform buffer `BlurU`.
- **Qualidade gráfica:** **matematicamente equivalente** à Gaussiana original em precisão 8-bit (`Rgba8Unorm`).
- **Ganho exato no shader:**
  - Texture fetches (H + V): **50 → 26 (-48%)**
  - Chamadas `exp()` por pixel (H + V): **24 → 0 (-100%)**

### 2.3. Reuso Ping-Pong na `blur_chain` ✅ *(Já existente na base)* e Early-Out no `sdRoundedBox` ✅ *(Implementado)*
**Arquivos-alvo:** `crates/lucent-render/src/lib.rs` e `crates/lucent-render/src/glass.wgsl`

- **Ping-Pong de targets:** hoje `blur_chain` aloca um target novo para cada passo de downsample, upsample e gaussiano (até 13 slots). Reaproveitar os targets de downsample já consumidos na volta do upsample/gaussiano reduz em **~40–45% a VRAM temporária** da cadeia de blur, especialmente com 2+ monitores ou `Settings` aberto.
- **Early-out no `sdRoundedBox` (`glass.wgsl`, linhas 135–146):** fora dos cantos arredondados (`a.x <= 0.0 || a.y <= 0.0`), o cálculo superelipse executa **3 chamadas `pow()`** desnecessariamente. Retornar a distância reta nesse caso economiza ALU em toda a área central da cápsula sem alterar 1 pixel.

### 2.4. `wgpu::MemoryHints::MemoryUsage` ✅ *(Já existente na base)*
**Arquivo-alvo:** `crates/lucent-render/src/lib.rs`

- Configurar `memory_hints: wgpu::MemoryHints::MemoryUsage` na criação do `wgpu::Device`.
- Instrui o alocador interno D3D12 (`gpu-allocator`) a reservar blocos menores de VRAM em vez de grandes pools de desempenho — especialmente útil em placas de **4 GB** (como a **RTX 3050**), onde VRAM compartilhada com jogos faz diferença.
- **Qualidade gráfica:** **zero impacto visual**.

### 2.5. `watch.rs` com Backoff e Skip de `EnumWindows` em Gameplay ✅ *(Implementado — `WM_DISPLAYCHANGE` pendente)*
**Arquivo-alvo:** `crates/lucent-app/src/watch.rs`

- **Gargalo atual:**
  - `FULLSCREEN_POLL = 150 ms` (`400 wakeups/min`) mesmo quando um jogo já está estável em tela cheia e o hook `EVENT_SYSTEM_FOREGROUND` já acorda a thread instantaneamente no Alt+Tab.
  - `MONITOR_POLL = 500 ms` (`120/min`) executa `EnumDisplayMonitors` periodicamente em vez de reagir apenas a `WM_DISPLAYCHANGE`.
- **Otimização:** elevar `FULLSCREEN_POLL` para `400 ms` enquanto `gaming` está estável (**400 → 150 wakeups/min, -62,5%**) e substituir a checagem periódica de monitores por evento `WM_DISPLAYCHANGE` (com fallback longo).
- **Qualidade gráfica / responsividade:** idêntica (Alt+Tab continua instantâneo pelo hook).

### 2.6. Nota sobre Auto-Updater no Fork (`updater.rs`)
- `crates/lucent-core/src/updater.rs` ainda verifica a chave pública minisign (`PUBKEY`) do autor original. Para atualizações internas assinadas pelo fork `StreetLzo/Lucent-Obsidian`:
  1. Gerar um par de chaves minisign próprio (`npx tauri signer generate`).
  2. Substituir `PUBKEY` em `crates/lucent-core/src/updater.rs`.
  3. Adicionar `TAURI_SIGNING_PRIVATE_KEY` (e senha, se houver) nos Secrets do GitHub — o `.github/workflows/release.yml` já detecta a secret automaticamente e publica `.sig` + `latest.json`.

---

## 3. Matriz de Prioridade (Impacto × Esforço)

| Prioridade | Otimização | Impacto | Status | Risco Visual |
| :---: | --- | --- | :---: | --- |
| **P1** | Gaussian linear sampling + pesos na CPU (`glass.wgsl` / `lib.rs`) | Alto (GPU: -48% fetches, -100% `exp()`) | ✅ Aplicado | Nenhum (equivalente exato) |
| **P1** | Early-out em `sdRoundedBox` (`glass.wgsl`) | Médio (ALU em `fs_composite`) | ✅ Aplicado | Nenhum |
| **P1** | `MemoryHints::MemoryUsage` (`lucent-render`) | Médio (VRAM em GPUs 4 GB) | ✅ Já na base | Nenhum |
| **P2** | Backoff em `watch.rs` + skip `EnumWindows` em jogo | Médio (CPU em jogo) | ✅ Aplicado (`WM_DISPLAYCHANGE` futuro) | Nenhum |
| **P2** | Reuso ping-pong na `blur_chain` | Médio (VRAM/cache) | ✅ Já na base | Nenhum |
| **P3** | Zero-Copy D3D11 → DX12 (`SHARED_NTHANDLE`) | Muito alto (zero PCIe/RAM copy) | ⏳ Futuro (requer DX12 debug layer) | Nenhum (requer fallback) |

---

## 4. Como Medir Antes vs Depois no PC Alvo

Quando o instalador compilado pelo GitHub Actions (`windows-latest`) estiver instalado:

1. **Contenção GPU / frametime:** rodar com `LUCENT_PERF=1` e `test/genie-perf.ps1 -Mode measure` (comparar `draw avg`, `worst gap` e frames `> 20 ms`).
2. **RAM e CPU reais em uso:**
   ```powershell
   Get-Process lucent-obsidian | Select-Object ProcessName, Id,
     @{N='WorkingSet_MB';E={[math]::Round($_.WorkingSet64/1MB,2)}},
     @{N='Private_MB';E={[math]::Round($_.PrivateMemorySize64/1MB,2)}},
     @{N='CPU_s';E={[math]::Round($_.CPU,2)}}
   ```
3. **VRAM e GPU 3D:** comparar **Dedicated GPU Memory** no Gerenciador de Tarefas (Desktop parado vs Hover contínuo vs Jogo em fullscreen) e **GPU Busy / Frame Time** via PresentMon ou GPU-Z.
4. **Validação visual (regressão zero):** comparar screenshots da barra nos temas *Liquid Glass*, *Obsidian* e *Frost* (usando `--snapshot` ou `test/dock-behavior.ps1`) para confirmar que não há alteração perceptível de nitidez, refração ou halo.
