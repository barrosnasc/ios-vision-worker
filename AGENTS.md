# ios-vision-worker — arquitetura e regras

## Escopo e dispositivo

Alvo de projeto: iPhone 17 no Brasil, 512 GB de armazenamento, 8 GB de RAM,
chip A19. Não há Mac físico: gerar o projeto por XcodeGen e compilar com
GitHub Actions em `macos-15`. Instalação por **AltStore Classic**; AltServer
pode rodar em Windows. Manter um único app, um único bundle ID e nenhuma
extensão. Na conta gratuita há **3 apps ativos** (incluindo AltStore), até
**10 App IDs registrados em 7 dias**, e renovação da assinatura a cada 7 dias.
Não confundir o limite de apps ativos com o de App IDs.

A fase atual acrescenta Core ML sob demanda a estimativas persistentes, análise de metadados e validação modular Wasm do worker
ImageIO. O build resolve WasmKit pelo SwiftPM via XcodeGen no runner macos-15.
Preservar o alvo único de aplicação e o IPA Release sem assinatura.

## Arquitetura alvo

- `App/`: composição e estado de apresentação isolado em `@MainActor`.
- `Worker/`: actor `WorkerService`, fila serial FIFO com **1 job executando**,
  capacidade limitada e máquina de estados `idle`, `busy`, `conserving`.
  Amostrar `thermalState` e `os_proc_available_memory()`; recusar carga
  explicitamente com HTTP **429 ou 503**, JSON e `Retry-After`. O worker usa
  503 para conservação e fila cheia. A conservação prevalece sobre `busy`.
  `X-Job-ID` permite informar um UUID no POST. `GET /pipelines/jobs/{id}`
  consulta estado. `GET /pipelines/jobs` lista no máximo três jobs ativos/enfileirados. A OLED mostra o UUID curto do ativo e oferece cancelamento discreto. `DELETE /pipelines/jobs/{id}` remove pendentes ou sinaliza
  cancelamento cooperativo de um job em execução. Liberar o slot só após a
  etapa terminar e guardar apenas os últimos 64 estados terminais em memória.
- `HTTP/`: `NWListener`, HTTP/1.1 mínimo, limites de conexões/corpo/cabeçalhos,
  timeouts e roteamento, sem trabalho pesado na fila de rede.
- `Pipeline/`: execução fora da main thread. ImageIO lê metadados sem
  decodificar o bitmap no modo sem seleção. Inferência explícita decodifica/preprocessa
  em fila utility isolada. Aceleração futura: ImageIO, vImage e Metal atrás de
  interfaces isoladas. Medir duração real e atualizar EMA para `estimated_ms`.
- `Worker/DurationEstimator.swift` mantém a EMA de decode/load/infer/total
  por pipeline, modelo e faixa de bytes. Persistir atomicamente em Application
  Support. `POST /pipelines/estimate` recebe `input_bytes`; run publica
  `estimated_ms` e `confidence` e revalida `X-Max-Budget-MS` antes de executar.
- Guardar em memória os últimos 64 resumos de acesso (bytes, dimensões,
  resultado, pedido, metadados, análise e módulos Wasm tentados), sem conteúdo de imagem.
  Preservar o UUID completo no HTTP e os dados extraídos antes de falhas posteriores.
  `avg_ms` usa os últimos 64 sucessos sem espera (fila + execução); a série de
  até 30 pontos tem intervalo mínimo de 2 s, ocupação FIFO real e latência
  desconhecida quando não há conclusões. Uso não representa CPU/GPU. Desconexão/timeout cancela
  a Task da requisição e encaminha cancelamento cooperativo ao worker; a FIFO
  só avança depois da saída do pipeline ativo.
- Ao parar o listener por background, remover jobs aceitos que aguardam e
  sinalizar cancelamento cooperativo ao job ativo. Cancelamentos não incrementam
  `completed_jobs`/`failed_jobs` nem a EMA. Contar centralmente somente os jobs
  admitidos que terminem em `completed` ou `failed`; recusas antes da admissão
  não entram nos contadores. Proteger start/stop com gerações para ignorar
  callbacks atrasados quando o app alternar rapidamente entre background e
  primeiro plano.
- `Runtime/` interpreta `analyze.wasm` (Rust determinístico, compilado em release
  e incluído no bundle pelo CI), com ABI JSON `alloc/analyze_metadata`, memória
  exportada e ponteiro/tamanho empacotados como no HUD. A análise usa somente
  metadados do ImageIO (orientação, proporção, pixels/MP, frames, alpha e triagem);
  não decodificar bitmap nem inventar luminância/contraste. Validar schema e
  limitar entrada/saída a 4 KiB. `validate.wasm` mantém sua ABI independente.
  O runtime interpreta validate.wasm via WasmKit, sem imports do host. Usar
  Documents antes do bundle e fallback nativo apenas para ausência de módulo.
  `X-Wasm-Wait-MS` ativa a etapa de teste `wait.wasm`, que importa
  `env.wait_ms` com espera limitada e checagens de cancelamento. Jobs cancelados
  e de teste de espera ficam fora da EMA. O README contém os comandos curl.
- `Runtime/OLEDUIRenderer.swift` carrega opcionalmente `Documents/ui.wasm`.
  Entrada/saída são JSON UTF-8 na memória linear: `alloc(i32)->i32` devolve a
  área de entrada e `render_ui(i32,i32)->i64` devolve `(out_ptr << 32) | out_len`.
  Limitar cada renderização a 8 linhas e 4 seções. Os painéis Resumo/Fila/Acessos/
  Dados/Uso/Rede são selecionados no host por `ui_page`; `access_page` pagina quatro dos
  oito acessos recentes por vez; Dados pagina um acesso por vez. Uso recebe
  `avg_ms`, `latency_samples` e `usage_series`, com sparklines de ocupação/latência. Enviar `app_version` e `server_message` para
  observabilidade; preservar os mesmos dados no fallback nativo e manter os
  controles Sleep/cancelamento fora da rolagem. Ausência, trap, limite ou JSON inválido
  usa a OLED SwiftUI nativa. `sleep_mode` é um booleano aditivo na entrada;
  preservar compatibilidade com módulos antigos. Sleep/Acordar, brilho,
  idle timer, pixel shift e ação de cancelamento continuam no host.
- `Models/`: cache por orçamento: roles YOLO leves podem coexistir (reserva conservadora de
  256 MiB por role, 768 MiB no conjunto); embeddings/tagger continuam exclusivos,
  com despejo explícito dos demais antes de carregar. Teto de planejamento de **~4,5 GB
  de RAM para o processo inteiro**, sujeito ao limite real imposto pelo iOS.
  Nunca interpretar esse teto como memória garantida. CoreMLRunner carrega
  Documents/models/{siglip,dino,ccip,danbooru}/model.mlpackage ou model.mlmodelc,
  com manifest certificado por paridade ONNX/Core ML >=0,999. Não substituir pesos
  nem inventar inferência. Prefixo/tagger aliases e steps vêm da query HTTP, corpo
  é imagem crua. Seguir exatamente o perfil Python (DINO 672, WD14 BGR/NHWC,
  JPEG draft, Lanczos, EXIF, vetores L2 768d). Qwen/Reranker ficam locais.
  Aviso de memória, background e conservação invalidam/liberam o slot; uma
  prediction síncrona não é interrompida à força. Não liberar FIFO antes de sair.
  Publicar active_model real, pedido e modelos executados; não guardar vetores no
  histórico. EMA coreml-v1 é isolada por seleção de steps e faixa de bytes.
  Testes usam modelo gerado apenas no bundle XCTest, nunca no app principal.
  Paridade dos tensores não substitui comparar imagens no iPhone: ImageIO/Pillow
  podem diferir no decode. Não afirmar paridade de produção sem medições reais.
- `UI/`: fundo preto; abrir/retornar ao primeiro plano mantém o brilho normal
  do iOS e `isSleepMode = false`. O botão nativo **Sleep**, acessível nos layouts
  nativo e Wasm, salva o brilho atual e ativa manualmente o teto OLED <=12%
  (sem aumentar brilho menor) e a proteção de tela completa em movimento (~22 pt/s configurável).
  Sem interação por 120 s, entrar em Sleep com cena e HTTP ativos. Toques/cliques/rolagens
  reiniciam o prazo; toque global acorda. Ocultar abas, gráficos, cabeçalho e rodapé
  no Sleep e mover todo o bloco de estado dentro da Safe Area. Movimento reduzido
  usa mudanças discretas a cada 30 s.
  **Acordar** restaura o brilho salvo e interrompe o pixel shift. Sair do
  primeiro plano, parar o servidor ou receber a notificação de término também
  sai do Sleep e restaura brilho/temporizador de modo síncrono, antes de awaits.
  O término forçado não garante callbacks. Manter
  `UIApplication.shared.isIdleTimerDisabled = true` apenas enquanto o servidor
  estiver ativo e a cena ativa, independentemente do Sleep. Pixel shift reduz
  exposição fixa; não oferece garantia contra burn-in.

## Regras para alterações

Modelos novos devem ser instaláveis por manifestos/perfis e arquivos, sem adicionar
nomes, pesos, dimensões ou prompts ao código Swift/C++. Implementar backends por
arquitetura/contrato; uma arquitetura já suportada não exige novo IPA por modelo.
Validar explicitamente os limites de cada backend. O primeiro perfil GGUF é WeMM;
ele é configuração externa ao app, não uma exceção com código dedicado.

Ferramentas pessoais de publicação e suas configurações ficam fora deste
repositório. Não versionar caminhos locais, contas pessoais ou configuração
de serviços do computador.

### Entrega pelo AltStore

- Incrementar `MARKETING_VERSION` e/ou `CURRENT_PROJECT_VERSION` em `project.yml`
  antes do build de uma atualização; conferir a versão/build no IPA resultante.
- Antes de pedir instalação manual de um IPA, verificar o publicador local e a
  fonte já usada pelo AltStore. O processo automático acompanha `main`; um build
  aprovado em outra branch não será publicado automaticamente. Nesse caso,
  publicar explicitamente o run aprovado pelo mesmo mecanismo de validação,
  preservando as demais entradas e versões da fonte.
- Validar o SHA do commit, sucesso do CI, bundle ID, versão/build, ausência de
  assinatura/extensões e SHA-256 do IPA e do asset publicado. Confirmar por nova
  leitura que a fonte oferece a versão e o download esperados antes de anunciar
  a atualização como disponível.
- Conferir também a URL pública `raw.githubusercontent.com` consumida pelo
  AltStore, além da API do GitHub: caches podem servir a versão anterior.
  Se houver divergência, informar a propagação pendente e oferecer o release
  verificado ou a fonte fixada no commit publicado, sem confundir publicação
  no repositório com disponibilidade em todos os caches.
- Publicação na fonte e instalação são etapas distintas: assinatura/atualização
  ocorre pelo AltStore. Preservar o mesmo app e seus Documents; não afirmar que
  a versão está instalada ou que houve inferência no iPhone sem verificar.
- Manter scripts, caminhos, contas e configuração do publicador fora do
  repositório; registrar aqui somente o contrato e as verificações de entrega.

1. Manter sempre compilável por `xcodebuild`, inclusive Release para dispositivo,
   com `CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""`.
   `project.yml` é a fonte de verdade; não editar `.xcodeproj` manualmente.
2. Nunca bloquear a main thread com I/O, parsing de imagens, inferência ou Wasm.
   A UI publica snapshots; a admissão e a fila pertencem ao actor do worker.
3. Manter os módulos isolados por contratos pequenos. Um actor pode reentrar
   durante `await`; preservar o dreno explícito da FIFO para impedir paralelismo.
4. Revalidar conservação na admissão e antes de executar cada job; não acumular
   trabalho sem limite. Liberar dados e modelos explicitamente ao cancelar.
5. Manter `active_model` nulo até existir um modelo realmente carregado. Métricas
   devem representar medições, nunca números fictícios de benchmark.
6. Não adicionar entitlements privilegiados, extensões, code signing ou secrets
   ao CI. Não prometer execução contínua em background: este é um worker de tela
   ativa. O HTTP inicial destina-se a uma LAN confiável, sem autenticação/TLS.
7. Validar Swift/YAML e executar os testes relevantes. O build iOS definitivo
   precisa do SDK Apple no runner macOS; parsing no Linux não substitui esse build.

## Previews e métricas de sessão OLED

- Preview opcional em UserDefaults, pixels e caixas somente em RAM: oito acessos,
  até 256 × 256 RGBA8 por miniatura (~2 MiB no total). Gerar fora da main thread;
  desativação e aviso de memória limpam e invalidam capturas em andamento.
- Catálogo YOLO, preferências, previews e proteção Sleep pertencem ao host SwiftUI,
  disponíveis também com HUD Wasm. Não enviar pixels pela ABI Wasm.
- Contar cargas frias bem-sucedidas e trocas de identidade separadamente;
  reutilização zera a sequência de trocas. Quatro trocas consecutivas alertam
  possível thrashing. Preservar o ownership do cache na fila serial Core ML e a exclusividade dos pesados.
- `cancellation_requests` inclui finalizados e ativo cancelando; `cancelled_jobs`
  continua terminal. Nunca antecipar a liberação da FIFO ao pedir cancelamento.
