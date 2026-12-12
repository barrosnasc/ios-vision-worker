# ios-vision-worker

O app SwiftUI recebe imagens pela LAN, lê metadados via ImageIO e
analisa-os com um módulo WebAssembly real (`analyze.wasm`), podendo também
validá-los com uma regra local (`validate.wasm`). O worker mantém uma FIFO serial,
aplica limites térmicos e de memória e estima durações por perfil de entrada.
A versão **0.6.0 (22)** acrescenta o backend GGUF de embeddings por manifesto e mantém a coexistência de modelos leves por orçamento
de memória e WebSocket binário v1 para YOLO/cascata ALPR e embeddings, com
créditos e cancelamento cooperativo. Mantém as correções da interface, dos previews
em RAM e da navegação Acessos → Dados introduzidas na versão 0.5.1, além do
job de CI próprio para Rust/JXL.
Inclui Sleep OLED em movimento, auto-sleep de 2 minutos, previews opcionais,
catálogo YOLO na tela e métricas de trocas do slot.
Mantém detecção opcional YOLO11 no cache Core ML com orçamento de memória, cache do codec no CI,
identificação de jobs e cancelamento
cooperativo via HTTP. Usa libjxl estático via Rust para miniaturas JXL
**VarDCT lossy**, com `effort=3` e qualidade perceptual configurável, mesmo sem
escrita JXL no ImageIO. O
pipeline mantém inferência Core ML sob demanda para SigLIP, DINO, CCIP e Danbooru;
os pesos são instalados separadamente em Documents/models/.
A versão e o build ficam em `MARKETING_VERSION` e `CURRENT_PROJECT_VERSION`
no `project.yml`; o `Info.plist` referencia esses valores e o HUD lê o bundle
resolvido. Os módulos Rust acompanham a versão do app em `Cargo.toml`/`Cargo.lock`.
`/health` não define uma versão independente do servidor. O workflow
`Build unsigned iOS IPA` dispara com push na `main` (ou `workflow_dispatch`),
sem exigir tags ou interpretar o número da versão como gatilho.

Alvo de projeto: **iPhone 17, 512 GB, 8 GB de RAM, A19, no Brasil**. Deployment
target **iOS 18.0** (também executa no iOS 26+). A compilação usa o SDK do Xcode
disponível no runner `macos-15`; não exige Mac físico nem conta paga de developer.

## Estrutura

```text
AGENTS.md                         arquitetura alvo e regras para próximas fases
ios/VisionWorker/
  project.yml                     fonte de verdade do projeto XcodeGen
  Resources/Info.plist             permissões, Bonjour e WorkerPort (8085)
  Sources/
    App/                          composição SwiftUI e AppState (@MainActor)
    Worker/                       estado, recursos, FIFO e EMA
    HTTP/                         NWListener, parser HTTP e IP local
    Pipeline/                     ImageIO e adapter Rust JXL fora da main thread
  JXLEncoder/                     encoder estático Rust e ABI C (sem slot ML)
    Runtime/                      ABI Wasm de pipeline e renderização OLED
    Models/                       runner Core ML e cache por classe de peso
    UI/                           OLEDStatusView
  Tests/                          conservação, FIFO, ImageIO, EMA, orçamento e UI Wasm
  Examples/                       módulos Rust sem WASI: analyze.wasm e ui.wasm
scripts/validate.py               validação de sintaxe/configuração no Linux/macOS
.github/workflows/build-ios-ipa.yml
```

## Gerar o IPA pelo GitHub Actions

1. Publique estes arquivos em um repositório GitHub, na branch `main`, com Actions
   habilitado. Um push para `main` inicia o workflow; também é possível usar
   **Actions → Build unsigned iOS IPA → Run workflow**.
2. O job `validate` no Ubuntu valida YAML, plist, versões e sintaxe Swift.
   O job `wasm` compila/testa Rust e verifica a ABI dos binários com Wasmtime,
   publicando `VisionWorker-Wasm`. Em paralelo ao Wasm, o job `codec` em
   `macos-15` prepara e testa Rust/JXL e publica `VisionWorker-JXL`. Depois,
   o job `build`, em outro runner macOS da mesma arquitetura/toolchain, verifica
   os artefatos, prepara os modelos sintéticos de teste, resolve SwiftPM, inicia
   o simulador, compila com `build-for-testing` e executa com `test-without-building`.
   O gate exige os 137 XCTests sem falhas antes do Release para
   `generic/platform=iOS`, com deployment target iOS 18.0, sem assinatura.
3. Baixe o artefato **VisionWorker-unsigned** da execução concluída. Extraia o ZIP
   do artefato: dentro dele estará **VisionWorker-unsigned.ipa**, cujo conteúdo é
   `Payload/VisionWorker.app`. O IPA não é instalável diretamente sem assinatura.
   O artefato **VisionWorker-Wasm** contém `analyze.wasm` e o novo `ui.wasm`.

Nenhum certificado, provisioning profile, secret ou entitlement especial é
necessário. O workflow não publica releases nem envia o app à App Store.

## Geração reprodutível e validação local

O `.xcodeproj` é gerado e ignorado pelo controle de versão. No macOS, com Xcode e
XcodeGen instalados, use Xcode 16+ (Swift 6) com acesso ao GitHub para resolver WasmKit 0.2.2 e suas dependências SwiftPM:

```bash
brew install xcodegen
scripts/build-wasm.sh build/wasm
cp build/wasm/analyze.wasm ios/VisionWorker/Resources/analyze.wasm
xcodegen generate --spec ios/VisionWorker/project.yml
xcodebuild \
  -project ios/VisionWorker/VisionWorker.xcodeproj \
  -scheme VisionWorker -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
```

XcodeGen também suporta geração no Linux, desde que o toolchain Swift esteja
instalado. Por exemplo, compile a versão 2.46.0 do gerador com Swift 6.1+:

```bash
git clone --depth 1 --branch 2.46.0 https://github.com/yonaskolb/XcodeGen.git /tmp/XcodeGen
swift build --package-path /tmp/XcodeGen -c release --product xcodegen
/tmp/XcodeGen/.build/release/xcodegen generate --spec ios/VisionWorker/project.yml
```

Use a mesma versão de XcodeGen nos ambientes que precisarem produzir o mesmo
projeto; o CI registra as versões de XcodeGen e Xcode nos logs. A geração não
abre o Xcode. **Compilar para iOS e executar XCTest requerem o SDK Apple no macOS**;
o Linux pode gerar o projeto e validar sintaxe, sem compilar UIKit/Network/ImageIO.
Referência: [XcodeGen](https://github.com/yonaskolb/XcodeGen).

Para validar todos os Swift, os dois YAML, o plist, a versão sincronizada e a
sintaxe bash do workflow, use Python 3.11 ou posterior:

```bash
python3 -m venv .venv
.venv/bin/pip install -r scripts/requirements-validation.txt
.venv/bin/python scripts/validate.py
```

O script usa `swiftc -frontend -parse` quando disponível; no Linux sem Swift usa
Tree-sitter Swift e verifica erros/nós ausentes. Opcionalmente, aceite uma gramática
local com `--swift-grammar /caminho/swift.so`. Isso valida sintaxe, não a resolução
dos tipos do SDK. O workflow faz os testes e o build real que completam a validação.

## Assinar e instalar com AltStore Classic

Sem Mac físico, utilize **AltServer em Windows**, conforme o
[guia oficial](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows).
Instale as dependências indicadas pelo guia, conecte/confie no iPhone, habilite a
sincronização Wi-Fi e instale AltStore Classic com seu Apple ID. Ative o Modo de
Desenvolvedor e confie no perfil quando solicitado pelo iOS. GitHub Actions gera
o binário; AltServer/AltStore fazem a assinatura pessoal e a instalação.

Transfira `VisionWorker-unsigned.ipa` para Arquivos no iPhone. Com AltServer aberto
e acessível na mesma rede, abra **AltStore Classic → My Apps → +**, selecione o IPA
e aguarde a assinatura/instalação. Abra Vision Worker e permita acesso à rede local.
Não use AltStore PAL para este procedimento.

A conta gratuita permite **3 apps ativos**, contando o próprio AltStore; mantenha
um slot para Vision Worker. Há ainda um limite separado de **10 App IDs por
semana**. Este projeto usa um bundle ID e nenhuma extensão. Renove antes dos
**7 dias** em **Refresh All**, mantendo AltServer acessível. Veja
[apps ativos](https://faq.altstore.io/altstore-classic/activating-apps),
[App IDs](https://faq.altstore.io/altstore-classic/app-ids) e
[renovação](https://faq.altstore.io/altstore-classic/your-altstore).

## Registro de módulos Wasm pela LAN

O registro aceita binários com até 12 MiB, usando `PUT` com o `.wasm` bruto no
corpo e um JSON compacto no cabeçalho `X-Module-Manifest`. Os cabeçalhos HTTP
continuam limitados a 16 KiB. O manifesto contém `id`, `kind` (`ui`, `analyzer`
ou `pipeline`), `abi_version` (1), `version`, `sha256`, `requires` e, para
analyzers/pipelines, `entry_step`. O ID usa letras ASCII minúsculas, dígitos,
`_` e `-`, com até 64 caracteres. Para `ui`, `requires` deve ser vazio.

```bash
API=http://192.168.1.50:8085
WASM=build/wasm/ui.wasm
HASH=$(sha256sum "$WASM" | cut -d ' ' -f 1)
MANIFEST=$(jq -cn --arg sha "$HASH" \
  '{id:"ui",kind:"ui",abi_version:1,version:"1.0.0",sha256:$sha,requires:[]}')
curl --fail-with-body -sS -X PUT "$API/modules/ui" \
  -H 'Content-Type: application/wasm' -H "X-Module-Manifest: $MANIFEST" \
  --data-binary "@$WASM"
curl --fail-with-body -sS "$API/modules" | jq .
curl --fail-with-body -sS -X POST "$API/modules/ui/rollback"
curl --fail-with-body -sS -X DELETE "$API/modules/ui"
```

O armazenamento em Application Support mantém os pares atual e anterior numa
geração imutável; a publicação troca o ponteiro da geração em uma operação.
O módulo dinâmico `ui` tem prioridade sobre `Documents/ui.wasm` e o bundle;
uma falha de renderização usa a interface nativa. O limite existente de 256 KiB
para renderizar a UI continua em vigor. A remoção retorna à busca anterior.

O upload verifica o hash e faz parsing com WasmKit 0.2.2, sem executar a
função `start` nem vincular imports. Para analyzers e pipelines, aceita apenas
imports de funções conhecidas do namespace `vision_v1`; essa verificação não
garante que suas assinaturas sejam compatíveis. Portanto, aceitar o upload não garante que
o módulo possa ser instanciado ou executado. O runtime atual não impõe timeout
de instruções: instale apenas módulos confiáveis. Os `entry_step` dinâmicos de
analyzers/pipelines aparecem em `supported_steps` para descoberta e podem ser
selecionados nos endpoints de pipeline.
O fluxo existente de `analyze.wasm` permanece inalterado.

O runner isolado da ABI `vision_v1` usa `run(i32) -> i32` e uma memória
exportada como `memory`. O argumento de `run` é o handle da imagem inicial,
ou zero quando não há imagem; `host_read_input` recebe os bytes de entrada e
`host_write_output` define os bytes retornados ao host. O payload e a saída
são limitados a 64 KiB, o log a 1 KiB e a memória Wasm a 4 MiB. Os retornos
negativos são `-1` memória inválida, `-2` capacidade insuficiente, `-3` handle
inválido, `-4` prazo/cancelamento e `-6` argumento
inválido; `-7` indica falha do backend nativo. As chamadas de YOLO e embeddings
usam a fila e o cache Core ML existentes, e JPEG XL usa o encoder libjxl. Calls que acessam memória durante
`start` retornam `-1`, pois a memória exportada só fica disponível após a
instanciação. O timeout é cooperativo: código Wasm que não chama o host pode
continuar executando além do prazo; o slot só pode ser liberado após seu retorno.

Para executar um step publicado, envie a imagem normalmente e informe o
`entry_step` na query. O JSON retornado contém `plugin_outputs`, com `step`,
`module` e `output_base64` para cada módulo executado. O payload de entrada do
módulo contém `step` e `image`; a imagem permanece nativa no handle passado a
`run`. A saída final por `host_write_output` tem limite de 64 KiB.

```bash
curl --fail-with-body -sS "$API/pipelines/run?steps=custom" \
  -H 'Content-Type: image/jpeg' --data-binary @foto.jpg | jq .
```

No WebSocket v1, um módulo de tipo `pipeline` pode ser selecionado no campo
`model_role` da mensagem `configure`. Seu resultado aparece em `plugin_outputs`;
erros `wasm_trap` e `wasm_timeout` devolvem os créditos do frame à sessão.

## Usar e testar na LAN

Deixe o app aberto em primeiro plano, na mesma LAN do computador. A tela mostra
versão do app, IPv4 local, porta, estado, temperatura, memória disponível, contadores e o estado do job ativo (ou “nenhum”). O botão discreto “Cancelar job” sinaliza o cancelamento cooperativo. O app
mantém o brilho configurado no iOS ao abrir ou voltar ao primeiro plano
(`isSleepMode = false`). O botão **Sleep**, disponível nos layouts nativo e Wasm,
salva o brilho atual e aplica o teto de **12%**, sem aumentar brilho menor.
Após **120 segundos sem interação**, com o HTTP ativo e a cena ativa, o app
entra em Sleep automaticamente. Toques, cliques e rolagens reiniciam o prazo;
requisições HTTP não contam como interação. O Sleep oculta toda a navegação,
cabeçalho e rodapé e move um único bloco de estado sobre preto puro, dentro da
Safe Area. O bloco mostra atividade/job, slot, fila e jobs concluídos.
**Tocar em qualquer lugar** acorda imediatamente e restaura o brilho salvo.
Em **Rede → Preferências do app**, a velocidade pode ser ajustada entre 5 e
80 pt/s (padrão **22 pt/s**, persistido). Com Movimento Reduzido do iOS, o bloco
muda discretamente de posição a cada 30 s, sem animação contínua.
O Sleep só altera a apresentação; o worker continua
atendendo normalmente. O bloqueio automático fica desativado enquanto o HTTP
estiver pronto e a cena ativa, independentemente do Sleep.
Ao perder o primeiro plano, o app sai do Sleep e restaura o brilho/bloqueio
automático; no background também encerra o listener. A notificação de término
do iOS executa a mesma restauração quando entregue; o encerramento forçado não
garante callbacks. O iOS
pode suspender o processo; não há suporte a worker permanente em background.
Ao parar o listener, os jobs já aceitos na fila são finalizados como
`cancelled` e o job ativo recebe cancelamento cooperativo. A fila só libera o
slot após o pipeline ativo sair; ao voltar ao primeiro plano, uma nova geração
do listener reativa a admissão. Eventos atrasados do ciclo anterior são
ignorados para evitar que uma transição rápida deixe o worker no estado errado.

Troque o IP abaixo pelo exibido no iPhone. Para outra porta, altere `WorkerPort`
em `Resources/Info.plist` e gere um novo build (padrão **8085**).

```bash
curl --fail-with-body http://192.168.1.50:8085/health

curl --fail-with-body --max-time 60 \
  -H 'Content-Type: image/jpeg' \
  --data-binary @foto.jpg \
  http://192.168.1.50:8085/pipelines/run
```

`GET /health` retorna `status`, `state`, `thermal_state`, `available_memory_mb`,
`queue_depth`, `active_model`, `completed_jobs`, `failed_jobs`, `estimated_ms`,
`confidence`, `supported_steps`, `thumbnails_generated` e `jobs`. O array `jobs` contém somente o job ativo e os aguardando, com `job_id`, `state`, `queue_wait_ms` e `queue_order` (`0` é o ativo).
Os contadores incluem apenas jobs admitidos que terminam em `completed` ou
`failed`. Recusas antes da admissão (por exemplo, fila cheia ou orçamento
excedido) e jobs `cancelled` não contam como falha/conclusão. Uma falha depois
da admissão, inclusive revalidação do orçamento ao sair da fila, conta como
falha; somente jobs concluídos sem erro entram na EMA.
`active_model` identifica o modelo realmente carregado no slot Core ML (ou `null`); a estimativa começa em `null` e usa EMA
(alpha 0,2) do perfil do último job concluído nesta sessão. A memória é reportada em MiB, apesar do nome
do campo exigido `available_memory_mb`; não representa RAM física total.

`POST /pipelines/run` aceita **bytes crus de uma imagem** com seleção pela query
(`Content-Type: image/*` ou `application/octet-stream`), JSON com `image_base64`
ou multipart/form-data com um campo `image` (alias `file`). Todos usam
`Content-Length`; o limite de 12 MiB aplica-se ao envelope HTTP inteiro.
JSON e multipart aceitam `steps`, `models`, `thumb_max_size` e `thumb_quality`.
Não repita o mesmo parâmetro na query e no envelope.
Responde HTTP 200 após concluir o job, com `job_id`, `image` (`width`, `height`,
`format` como UTI, `frame_count`, `orientation`, `input_bytes`, `has_alpha`, `bit_depth`), `request`, `metrics` (`input_bytes`, `queue_wait_ms`,
`metadata_ms`, `decode_ms`, `load_ms`, `infer_ms`, `execution_ms`, `total_ms`),
`estimated_ms`, `confidence` e `wasm`. O relógio monotônico mede a leitura
ImageIO em `metadata_ms`; `decode_ms` inclui metadados e o pré-processamento
quando há inferência. `load_ms` e `infer_ms` medem trabalho Core ML real; no
modo de metadados são zero. O tempo total inclui fila e execução.

### Thumbnail JPEG XL stateless

`thumbnail` é um step independente: `steps=thumbnail` ou combinado com
`dino,thumbnail`, `ccip,thumbnail` ou `tagger,thumbnail`. Não entra em `models`
nem carrega/libera/expulsa o slot Core ML. Sem seleção, o comportamento continua
sendo somente metadados/Wasm. Regras de conservação e ciclo de vida continuam
podendo invalidar o slot independentemente do step.

```bash
# Imagem crua e query, compatível com o contrato anterior:
curl --fail-with-body -H 'Content-Type: image/jpeg' --data-binary @foto.jpg \
  'http://192.168.1.50:8085/pipelines/run?steps=thumbnail&thumb_max_size=512&thumb_quality=0.82'

# Multipart; steps também aceita uma lista JSON, como ["dino","thumbnail"]:
curl --fail-with-body -F 'image=@foto.jpg;type=image/jpeg' \
  -F 'steps=dino,thumbnail' -F 'thumb_max_size=512' -F 'thumb_quality=0.82' \
  http://192.168.1.50:8085/pipelines/run

# Estimativa isolada por steps, parâmetros de thumbnail e faixa de bytes:
curl --fail-with-body -H 'Content-Type: application/json' \
  -d '{"input_bytes":100000,"steps":["thumbnail"],"thumb_max_size":512,"thumb_quality":0.82}' \
  http://192.168.1.50:8085/pipelines/estimate
```

O payload JSON de execução usa, por exemplo,
`{"image_base64":"...","steps":["thumbnail"],"thumb_max_size":512,"thumb_quality":0.82}`.
`thumb_max_size` é inteiro, padrão 512, limitado a 1–4096 pixels para limitar
alocações; `thumb_quality` é finito entre **0.0 e 1.0**, padrão 0.82.
O encoder principal é [libjxl 0.13.0](https://github.com/libjxl/libjxl/tree/v0.13.0),
ligado estaticamente via Rust: usa **VarDCT lossy**, `effort=3`, sem parallel runner.
A distância vem de `JxlEncoderDistanceFromQuality(100 * thumb_quality)`, como no
[encoder JXL do libvips](https://github.com/libvips/libvips/blob/master/libvips/foreign/jxlsave.c).
Para `Q=100*q >= 30`, `distance=0.1 + (100-Q)*0.09`; abaixo disso,
`distance=(53/3000)*Q² - (23/20)*Q + 25`. Exemplos: **0.8 → 1.9**,
0.82 → 1.72, 0.9 → 1.0. Somente **q >= 0.99** solicita lossless Modular
explícito, `distance=0`, perfil original e pixels exatos. Reduzir qualidade agora
aplica quantização perceptual; não simula lossy reduzindo cores antes de lossless.
O alvo de 18–35 KB para 360×360 depende do conteúdo; não é um limite de bytes
nem garantia de ausência de diferenças visuais. A latência deve ser medida no
iPhone em `thumbnail_ms`, incluindo decode/resize/sRGB/base64; ~100 ms é uma
meta a verificar no aparelho, não um benchmark inferido do host.
O maior lado é limitado ao tamanho original: imagens pequenas não sofrem upscale.
EXIF é aplicado aos pixels.
A miniatura é convertida para RGB/sRGB opaco de 8 bits (alpha sobre branco),
sem metadados pessoais. O pré-processamento dos modelos permanece independente,
preservando a leitura de amostras e o perfil Python existente.

A resposta acrescenta `thumbnail` com `data_base64`, `format: "jxl"`,
`mime_type: "image/jxl"`, `width`, `height` e `byte_size` reais. `thumbnail_ms`
fica em `metrics` e `timings`, separado de `load_ms`/`infer_ms`; inclui decode
quando necessário, resize, conversão, encoding e base64. A EMA de pedidos com
thumbnail usa `image-steps-v1`, separada dos perfis Core ML anteriores.

ImageIO gera o thumbnail com `CreateThumbnailFromImageAlways` e transformação
EXIF quando ainda não há bitmap reutilizável. Pedidos combinados reaproveitam o
CGImage original de DINO/CCIP (e de outros modelos com o mesmo decode). O tagger
preserva seu JPEG draft 2/4/8: reutiliza esse bitmap se tiver resolução suficiente;
caso contrário, um segundo decode limitado ao thumbnail preserva a qualidade e
a resolução solicitadas. Bitmaps existem somente durante o pedido.

`GET /health` acrescenta `supported_steps` e `thumbnails_generated`. Só anuncia
`thumbnail` após um teste real de encoding, assinatura e decode de um JXL 8×8
no próprio dispositivo/runtime. A existência da [UTI public.jpeg-xl](https://developer.apple.com/documentation/uniformtypeidentifiers/uttypejpegxl)
não garante escrita; [ImageIO informa seus destinos disponíveis](https://developer.apple.com/documentation/imageio/cgimagedestinationcopytypeidentifiers%28%29).
A capability verifica o encoder Rust/libjxl com o mesmo caminho
lossy usado nos pedidos. Ele é o encoder principal, inclusive se ImageIO oferecer
escrita: isso mantém VarDCT/effort/distance consistentes entre dispositivos.
O caminho nativo permanece opt-in interno para diagnóstico e ainda faz fallback
Rust se a finalização falhar. A falta de encoder nativo **não retorna
`jxl_encoder_unavailable`** quando Rust está funcional. `501 jxl_encoder_unavailable`
indica probe sem encoder funcional; falhas reais de encoding retornam
**422 `jxl_encoding_failed`**.
Nunca substitui por JPEG/WebP. Imagem inválida retorna **422 `invalid_image`**;
parâmetros inválidos retornam **400**. Falhas após inferência preservam o modelo
ativo e os metadados/tempos dos passos já executados no histórico.

`JXLEncoder/` contém a crate `visionworker-jxl`, o header C e os locks de
versões. A ABI `vw_jxl_encode` recebe RGB8/RGBA8 sRGB contíguo, dimensões e
quality, retorna um buffer com proprietário Rust e um código de status;
`vw_jxl_free` libera e zera o handle. O adapter Swift copia os bytes para `Data`
e sempre libera o buffer. Limites de 1–4096 por lado, tamanho exato do buffer,
quality finita e contenção de panic são verificados na fronteira FFI. O decode,
EXIF, resize e conversão para sRGB continuam no host, na fila utility; a FIFO
espera a saída síncrona do encoder inclusive após cancelamento.

O CI executa `scripts/build-jxl.sh` antes de gerar o projeto. Esse script testa
a crate e a ABI C no host e cria `build/jxl/VisionWorkerJXL.xcframework` estático para
`aarch64-apple-ios` e simulador universal (`aarch64-apple-ios-sim` e
`x86_64-apple-ios`). Requer CMake e o compilador C++ do host/Xcode; o CI instala
CMake se necessário. `jpegxl-src=0.13.0` fornece fontes/build tooling apenas em
build-time, fixados com checksum no Cargo.lock, incluindo Highway/Brotli/skcms.
O app liga somente libjxl e dependências estáticas, o pequeno shim C++ próprio,
o adapter Rust e o runtime C++ do sistema (`libc++`); não exige libjxl instalado,
download de submódulos no build, frameworks dinâmicos, extensões, assinatura
adicional ou novos App IDs. Nenhum wrapper Rust GPL entra no app. jxl-oxide é
um decoder independente usado apenas nos testes Rust. As licenças acompanham o
bundle; [BUILDING.md](ios/VisionWorker/JXLEncoder/BUILDING.md) descreve o build.

HUD Swift e `ui.wasm` exibem contagem JXL no resumo e bytes/tempo no painel
Dados, preservando badges e eventos do cache. O histórico não guarda base64 nem
pixels. O contador inclui somente jobs concluídos com thumbnail; cancelados e
falhas ficam fora dele e da EMA, como os demais steps.

Os XCTest cobrem contrato raw/JSON/multipart, EXIF 1–8, resize, reutilização,
slot real DINO/CCIP/tagger, telemetria, falha pós-inferência e capability.
Os testes Swift forçam o encoder Rust sem suporte nativo, incluindo capability,
HTTP 200, magic bytes, dimensões, qualidades 0.0/0.1/0.8/0.99/1.0, tamanho 1×1 e cache de
DINO/CCIP/tagger, sem `XCTSkip` por ausência do encoder ImageIO. Os testes Rust
fazem roundtrip RGB/RGBA com jxl-oxide (inclusive 1×N/N×1), verificam VarDCT no
bitstream lossy, pixels exatos em lossless explícito, mapeamento de qualidade,
parâmetros/limites e alocação/free da ABI C. A textura determinística 360×360 em
Q80 deve decodificar, ficar abaixo de 35 KB e ser pelo menos 3× menor que lossless;
o teste Rust mede PSNR e tempo do host, e o XCTest repete o caso com ImageIO. Valide também no iPhone
real a integração com o decoder ImageIO e os modelos de produção.

### Checklist macOS/Xcode e iPhone real

Na raiz do repositório, com Xcode completo selecionado em `xcode-select`,
Homebrew e rustup disponíveis. O preparo gera os módulos do app e os modelos
minúsculos **somente no bundle XCTest**, como no CI. Não instale esses modelos
como modelos de produção no telefone.

```bash
set -euo pipefail
brew install xcodegen cmake python@3.11 jq
python3.11 -m venv .venv-coreml
.venv-coreml/bin/python -m pip install coremltools==8.3.0 numpy==1.26.4 onnx==1.17.0 onnxruntime==1.20.1 Pillow==11.1.0
.venv-coreml/bin/python tools/test_coreml_tools.py
.venv-coreml/bin/python tools/generate_coreml_test_fixture.py ios/VisionWorker/Tests/Fixtures
.venv-coreml/bin/python tools/generate_yolo_test_fixture.py ios/VisionWorker/Tests/Fixtures
rustup toolchain install 1.96.0 --profile minimal --target wasm32-unknown-unknown
rustup run 1.96.0 scripts/build-wasm.sh build/wasm
rustup run 1.96.0 scripts/build-jxl.sh build/jxl
cp build/wasm/analyze.wasm build/wasm/ui.wasm ios/VisionWorker/Resources/
xcodegen generate --spec ios/VisionWorker/project.yml
SIMULATOR_ID=$(xcrun simctl list devices available --json | python3.11 -c 'import json,sys; print(next(d["udid"] for r,ds in json.load(sys.stdin)["devices"].items() if ".iOS-" in r and int(r.rsplit(".iOS-", 1)[1].split("-")[0]) >= 18 for d in ds if d.get("isAvailable") and d["name"].startswith("iPhone")))')
xcodebuild -project ios/VisionWorker/VisionWorker.xcodeproj -scheme VisionWorker \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES build
xcodebuild -project ios/VisionWorker/VisionWorker.xcodeproj -scheme VisionWorker \
  -configuration Debug -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath build/TestDerivedData -clonedSourcePackagesDirPath build/SourcePackages \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES test
```

O simulador precisa ter um runtime iOS 18 ou posterior instalado. Esses comandos
tratam warnings como erros. O teste JXL deve passar mesmo sem encoder nativo do
ImageIO; um fallback Rust funcional é obrigatório no simulador e no device.

Para o teste real abaixo, deixe o app ativo na LAN, sem outros clientes e sem
conservação/aviso de memória. Instale antes o **modelo DINO de produção com
manifest certificado** em `Documents/models/dino`. Ajuste IP e arquivo JPEG.
O primeiro POST aquece DINO; os dois pedidos seguintes devem manter
`active_model == "dino"`. As respostas ficam fora do repositório, em `/tmp`.

```bash
set -euo pipefail
API='http://192.168.1.50:8085'
IMAGE='/caminho/para/foto.jpg'
THUMB_CHECK_DIR=$(mktemp -d /tmp/visionworker-thumbnail.XXXXXX)
curl --fail-with-body -sS "$API/health" | jq -e '.supported_steps | index("thumbnail") != null'
curl --fail-with-body -sS --max-time 60 -H 'Content-Type: image/jpeg' \
  --data-binary "@$IMAGE" "$API/pipelines/run?steps=dino" | jq -e '.executed_models == ["dino"]'
BEFORE_MODEL=$(curl --fail-with-body -sS "$API/health" | jq -c '.active_model')
test "$BEFORE_MODEL" = '"dino"'
for STEPS in thumbnail dino,thumbnail; do
  curl --fail-with-body -sS --max-time 60 -H 'Content-Type: image/jpeg' \
    --data-binary "@$IMAGE" "$API/pipelines/run?steps=$STEPS" > "$THUMB_CHECK_DIR/$STEPS.json"
  jq -e '.thumbnail.format == "jxl" and .thumbnail.mime_type == "image/jxl" and .thumbnail.byte_size > 0 and .timings.thumbnail_ms >= 0' "$THUMB_CHECK_DIR/$STEPS.json"
  test "$(curl --fail-with-body -sS "$API/health" | jq -c '.active_model')" = "$BEFORE_MODEL"
done
jq -e '.executed_models == [] and .metrics.load_ms == 0 and .metrics.infer_ms == 0' "$THUMB_CHECK_DIR/thumbnail.json"
curl --fail-with-body -sS "$API/health" | jq -e '.active_model == "dino" and .recent_accesses[-1].cache_events == [{"model":"dino","disposition":"reused"}]'
python3.11 - "$THUMB_CHECK_DIR" <<'PYJXL'
import base64, json, pathlib, sys
for path in pathlib.Path(sys.argv[1]).glob('*.json'):
    response = json.loads(path.read_text())
    thumb = response['thumbnail']
    data = base64.b64decode(thumb['data_base64'], validate=True)
    assert len(data) == thumb['byte_size']
    assert data.startswith((b'\xff\x0a', b'\x00\x00\x00\x0cJXL \x0d\x0a\x87\x0a'))
    assert max(thumb['width'], thumb['height']) == min(512, max(response['image']['width'], response['image']['height']))
    path.with_suffix('.jxl').write_bytes(data)
    print(path.name, thumb['width'], thumb['height'], len(data), 'bytes JXL')
PYJXL
```

Se `thumbnail` não estiver em `supported_steps`, interrompa o caminho de sucesso:
isso indica que ambos os probes falharam; o retorno para uma imagem válida é
**501**, não um arquivo alternativo. A ausência de escrita nativa sozinha não
deve causar isso, pois o Rust está embutido.
Para inspecioná-lo, use `curl -sS -w '\nHTTP %{http_code}\n'` com o mesmo POST
isolado, sem `--fail-with-body`. Um POST com `--data-binary 'imagem-invalida'`
e `Content-Type: image/jpeg` deve responder **422 `invalid_image`**.

### Estimar e aplicar um orçamento

Consulte o perfil da imagem antes do upload informando o tamanho em bytes:

```bash
curl --json '{"input_bytes":524288}' http://192.168.1.50:8085/pipelines/estimate
curl --fail-with-body -H 'Content-Type: image/jpeg' -H 'X-Max-Budget-MS: 250' \
  --data-binary @foto.jpg http://192.168.1.50:8085/pipelines/run
```

A consulta retorna `estimated_ms`, `samples`, `confidence` e, após a primeira
amostra, `stages` com a EMA de cada duração. A chave usa o pipeline `metadata-analysis-v1` (isolado das medições anteriores),
modelo nulo e três faixas de entrada (até 256 KiB, até 2 MiB e acima de 2 MiB).
O run calcula essa faixa diretamente dos bytes recebidos. O histórico fica em
`Application Support/duration-v1.json`. Sem histórico utilizável, a previsão
inicial é uma heurística fixa de 100 ms. A primeira medição substitui esse valor.
`WorkerCalibrationSamples` no Info.plist controla a transição de `heuristic`
para `calibrated` (padrão 3). O run retorna a previsão atualizada para o perfil.

O teto opcional `WorkerMaxBudgetMS` no Info.plist e o orçamento do cliente
`X-Max-Budget-MS` aceitam milissegundos. Vale o menor teto. Na admissão e antes
de iniciar a execução, uma previsão acima do teto resulta em 503 com
`budget_exceeded` e `Retry-After`. O orçamento compara previsões; a duração
efetiva pode variar.

### Análise real de metadados em Wasm

A versão **0.2.0 (8)** inclui `analyze.wasm`, compilado do Rust sem dependências
em `Examples/image-metadata.rs`. O pipeline executa **ImageIO → espera opcional →
análise → validação opcional**, fora da main thread. O módulo calcula resolução
orientada (EXIF 5–8 trocam os eixos), proporção reduzida, área em pixels/MP e
flags determinísticas: `small_resolution` (<307.200 pixels), `large_resolution`
(>40 MP), `multi_frame`, `oriented`, `mirrored`, `alpha` e `extreme_aspect`
(um eixo maior que três vezes o outro). As flags auxiliam triagem; não recusam o job.
A orientação vem do primeiro frame, com padrão 1 quando ausente; largura/altura
originais continuam em `image`. Profundidade/alpha desconhecidos ficam ausentes.

Este módulo analisa **metadados**, sem decodificar bitmap ou receber os bytes da
imagem. `pixels_sampled: false` explicita o escopo: luminância, contraste e
histograma de pixels não são medidos. Metadados completos de EXIF/GPS e o conteúdo
da imagem não entram no histórico. `frame_count` descreve o contêiner; a análise
de dimensões/orientação refere-se ao primeiro frame.

A resposta preserva o contrato existente e acrescenta, por exemplo:

```json
{
  "request": {"mode":"metadata","content_type":"image/jpeg","input_bytes":1024,"analysis_module":"analyze.wasm"},
  "image": {"width":4000,"height":3000,"format":"public.jpeg","frame_count":1,"orientation":6,"input_bytes":1024,"has_alpha":false,"bit_depth":8},
  "wasm": {"engine":"WasmKit","status":"analyzed","modules":["analyze.wasm"],"analysis":{"schema_version":1,"kind":"metadata","display_width":3000,"display_height":4000,"aspect_ratio":"3:4","pixel_count":12000000,"megapixels":12.0,"flags":["oriented"],"pixels_sampled":false}}
}
```

Trecho ilustrativo do schema; tempos continuam sendo medidos por job. `request`
registra o modo, Content-Type declarado (limitado a 128 caracteres), bytes e os
parâmetros opcionais `wait_ms`/`max_budget_ms`. `analysis_module` identifica a etapa
solicitada pelo pipeline; `wasm.modules` lista os módulos efetivamente tentados,
na ordem. O estado final pode ser `analyzed`, `validated`, `waited` ou `fallback`.
Falhas preservam os metadados/resultado já calculados no histórico consultável
pelo UUID, inclusive quando a validação posterior retorna 422. Uma entrada que
falha no ImageIO não declara módulos que não chegaram a ser executados.

ABI de `analyze.wasm`, sem imports/WASI, com `memory` exportada:

```text
alloc(input_bytes: i32) -> i32
analyze_metadata(input_ptr: i32, input_len: i32) -> i64
# retorno: (output_ptr << 32) | output_len
```

Entrada JSON UTF-8 é o objeto `image` acima; saída é o objeto `analysis`.
Limites: arquivo 256 KiB, memória 4 MiB, tabela 1024 elementos e entrada/saída
4 KiB no runner. Ponteiros, exportações, JSON e schema são verificados. Cada job
usa uma instância nova. Módulo local inválido/trap/schema incompatível falha com
500; não é substituído silenciosamente. Somente a ausência permite seguir sem
análise Wasm (metadados nativos e demais etapas continuam disponíveis).
A ABI de `validate.wasm` permanece independente e compatível.

Para compilar no Linux em **release**, com Rust 1.96.0 e o target instalado:

```bash
rustup toolchain install 1.96.0 --profile minimal --target wasm32-unknown-unknown
rustup run 1.96.0 cargo build --locked --release --target wasm32-unknown-unknown \
  --manifest-path ios/VisionWorker/Examples/Cargo.toml
# O script também limita a memória, compila ui.wasm, executa testes e valida tamanhos:
rustup run 1.96.0 bash scripts/build-wasm.sh build/wasm
```

O script gera `build/wasm/analyze.wasm` e `build/wasm/ui.wasm`, aplica
`wasm-opt -Os` se disponível e `wasm-tools validate` quando instalado. Não há
binários gerados no controle de versão. Testes locais da ABI real (sem SDK Apple):

```bash
python3 -m venv .venv-wasm
.venv-wasm/bin/pip install wasmtime==51.0.0
.venv-wasm/bin/python scripts/test-wasm.py build/wasm
```

O CI compila o módulo e o inclui no app automaticamente, antes do XcodeGen.
Para substituir no iPhone sem recompilar o IPA, copie `analyze.wasm` para
**Arquivos → No Meu iPhone → Vision Worker**. O próximo job procura Documents
antes do bundle. Remover a cópia local restaura o módulo empacotado. Para atualizar
o gráfico/painel Wasm, copie também o novo **`ui.wasm`** para essa pasta; uma
cópia antiga personalizada continua válida e pode ignorar os novos painéis.
Instale apenas módulos confiáveis: o runtime não preempta loops sem retorno.

### Histórico, médias e gráficos

`GET /health` acrescenta `avg_ms` (ou null), `latency_samples` e `usage_series`.
Cada um dos últimos **64** acessos inclui UUID completo, pedido, metadados,
análise, estado, resultado, módulos tentados e duração. `GET /pipelines/jobs`
inclui o pedido dos jobs ativos/pendentes; `GET /pipelines/jobs/{id}` inclui
`request` e, após terminar, `access`. A memória retém somente resumos; os bytes
das imagens são liberados com os jobs. O histórico é da sessão, sem persistência.

`avg_ms` é a média aritmética dos últimos **64 sucessos sem espera de teste**,
medida em `total_ms` (fila + execução). Falhas, cancelamentos e `wait_ms` ficam
fora da média e da EMA. A EMA continua persistente por perfil, alpha 0,2; a média
é da sessão. `latency_samples` informa o tamanho atual da janela da média.

A série guarda até **30 pontos**, amostrados quando há snapshot, com intervalo
mínimo de **2 s**. Cada ponto contém `elapsed_s`, `usage_percent`, `latency_ms`
(opcional), `available_memory_mb` e `queue_depth`. Uso é a fração do intervalo
com pipeline ativo, **ocupação FIFO**, incluindo testes de espera. Não é uso de
CPU/GPU. A latência por ponto é a média das até 64 conclusões elegíveis mais
recentes daquele intervalo. Intervalos sem conclusões mantêm latência desconhecida.
Consultas frequentes ao health não criam pontos adicionais; após uma pausa, o
próximo ponto usa o intervalo real, sem fabricar amostras intermediárias.

O painel **Dados** percorre individualmente os oito acessos recentes com pedido,
metadados e análise. **Uso** mostra média/EMA e duas sparklines: ocupação em escala
fixa 0–100% e latência relativa ao pico da janela, em ms. `·` significa ausência
de amostra; pontos recentes ficam à direita. Os seis seletores ficam em duas
linhas, e o conteúdo rola com Sleep/cancelamento sempre acessíveis. O fallback
SwiftUI oferece os mesmos dados e gráficos, mesmo sem `ui.wasm`.

### Instalar uma regra Wasm

Em Arquivos, copie `validate.wasm` para a pasta do Vision Worker em **No Meu
iPhone**. O próximo job lê a versão local. Também é possível incluir um padrão
em `ios/VisionWorker/Resources/validate.wasm` ao compilar. Retirar a cópia
local restaura a regra do bundle ou a validação nativa (`native/fallback`).

Exemplo de regra que aceita imagens quadradas. Salve como `validate.wat` e
compile com `wat2wasm validate.wat -o validate.wasm` (WABT).

```wat
(module
  (func (export "validate") (param i32 i32) (result i32)
    local.get 0
    local.get 1
    i32.eq))
```

O host passa largura e altura. Retornar 1 aceita a imagem (`WasmKit/validated`);
outro valor produz 422 com `wasm_rejected`. Falhas no módulo produzem 500.
Cada job recebe uma instância isolada, sem WASI ou imports, com arquivo limitado
a 256 KiB, memória linear a 4 MiB e tabela a 1024 elementos. Instale regras
locais confiáveis: esta versão do interpretador não interrompe loops pelo tempo,
e uma regra que não termina ocupa a FIFO até reiniciar o app.

### Cancelamento para clientes que disputam o mesmo trabalho

`GET /health` anuncia **`"supports_cancel": true`**, independentemente do suporte
JXL. Cancelamento é uma operação de controle, não um step de imagem.
`POST /pipelines/run` aceita UUID opcional em `job_id` na query, no campo
multipart (ou JSON), ou no header `X-Job-ID`. Sem ID, o servidor gera um UUID.
IDs inválidos/conflitantes retornam 400; header e query podem repetir o mesmo
UUID. Campos duplicados entre query e payload são rejeitados. IDs admitidos
já existentes retornam 409. Use um UUID novo por imagem/tentativa.

O actor WorkerService é o registro em memória: associa o ID ao Task ativo ou
à continuação na FIFO, e retira a referência aos dados/Task ao terminar com
sucesso, erro ou cancelamento. Retém somente os últimos 64 estados terminais
para consulta/idempotência, sem imagens/vetores. Após essa janela (ou reinício),
um ID terminal antigo retorna `not_found`. A visibilidade começa na admissão;
um cancelamento antes de o POST ser admitido também retorna `not_found`.
O cliente deve consultar `/pipelines/jobs/{id}` até observar `queued`/`running`
antes de cancelar quando precisar de confirmação; não há tombstones de
cancelamento para IDs ainda desconhecidos.

As rotas aditivas leves e idempotentes são:

- `POST /jobs/{job_id}/cancel` (pode ter corpo vazio, sem Content-Length);
- `DELETE /jobs/{job_id}`;
- `POST /jobs/cancel`, JSON `{"job_ids":["UUID", "UUID"]}`: 1–64 IDs e até 8 KiB.
  Valida o lote inteiro antes de cancelar e retorna `{"results":[...]}` em ordem,
  incluindo IDs repetidos; não faz fail-fast por ID inexistente.

A resposta individual contém `job_id`, `status`, `state` (quando conhecido) e `capacity_released`.
`status` é `canceled` (cancelamento aceito, inclusive repetido),
`already_finished` (concluído/com erro) ou `not_found` (desconhecido/expirado).
O POST individual retorna 202 enquanto `state: "cancelling"` e
`capacity_released: false`; os demais resultados retornam 200. Lotes retornam
200 com o estado individual de cada ID. O POST original cancelado retorna 409
com `state: "cancelled"`, sem thumbnail/base64. As rotas legadas abaixo mantêm
seus códigos/estados existentes (`cancelled` com duas letras l).

**Capacidade:** cancelar um job pendente remove-o e libera sua vaga na FIFO
imediatamente. Em voo, o Task e a flag thread-safe de GCD são sinalizados;
checagens antes/depois de decode/resize, conversão RGB e encoding descartam o
resultado antes da cópia/base64 quando possível. ImageIO/libjxl e prediction
Core ML síncronos não oferecem interrupção forçada segura. A execução ativa
só libera o slot **depois de a chamada nativa retornar**, com limpeza de buffers;
não há lane paralela nem avanço antecipado da FIFO. Para abrir capacidade de
espera imediatamente, cancele também um job pendente. Cancelar não altera o
slot ML por conta própria; cancelados ficam fora de completed/failed/EMA.

O HTTP observa FIN/RST durante a execução e encaminha cancelamento ao worker;
clientes deste protocolo de uma requisição por conexão devem manter a conexão
aberta até a resposta (sem half-close da escrita ou pipelining). Timeout e
parada do servidor também sinalizam cancelamento.

```bash
WORKER=http://192.168.1.50:8085
JOB_ID=$(uuidgen)
curl -sS "$WORKER/health" | jq -e '.supports_cancel == true'
curl -sS -H 'Content-Type: image/jpeg' --data-binary @foto.jpg \
  "$WORKER/pipelines/run?steps=thumbnail&job_id=$JOB_ID" > /tmp/thumbnail-result.json &
# Consulte até observar queued/running; um thumbnail pequeno pode já ter terminado.
curl -sS "$WORKER/pipelines/jobs/$JOB_ID"
curl -sS -X POST "$WORKER/jobs/$JOB_ID/cancel"
curl -sS -X DELETE "$WORKER/jobs/$JOB_ID"
curl -sS -H 'Content-Type: application/json' \
  -d "{\"job_ids\":[\"$JOB_ID\"]}" "$WORKER/jobs/cancel"
```

Os XCTest cobrem IDs por todos os envelopes, cancelamento pendente liberando
capacidade, cancelamento ativo sem sobreposição de operações nativas, limpeza
em sucesso/erro/cancelamento, repetição/IDs desconhecidos, lote inválido sem
efeitos parciais, descoberta em health e cancelamento ao atravessar GCD.

### Consultar e cancelar jobs

`POST /pipelines/run` retorna o UUID do job em `job_id`. Para poder consultar
ou cancelar enquanto o POST estiver aberto, gere um UUID e envie-o em
`X-Job-ID`. O servidor rejeita com 409 um ID já em uso ou presente no histórico.

`GET /pipelines/jobs` lista no máximo quatro jobs ativos/enfileirados com `job_id`, `state`, `queue_wait_ms` e `queue_order`. `GET /pipelines/jobs/{id}` retorna `job_id` e `state` com HTTP 200 (202 durante
`cancelling`). Os estados são `queued`, `running`, `cancelling`, `cancelled`,
`completed` e `failed`. O worker guarda em memória o estado dos últimos 64
jobs finalizados. IDs desconhecidos ou expirados retornam 404.

`DELETE /pipelines/jobs/{id}` remove imediatamente um job pendente e retorna
200 com `cancelled`. Se estiver executando, retorna 202 com `cancelling` e
sinaliza cancelamento cooperativo. O próximo job só começa quando o anterior
sair do pipeline. Repetir o DELETE após a finalização devolve o estado terminal.
O POST original de um job cancelado termina com 409, `job_id` e
`state: "cancelled"`. Cancelamentos ficam fora dos contadores de conclusão e
falha e do histórico da EMA. ImageIO verifica o sinal nas fronteiras da leitura
de metadados. Um módulo que gira em loop sem chamar o host pode reter o slot.

### Exercitar a fila com espera Wasm

O cabeçalho `X-Wasm-Wait-MS` aceita de 1 a 10000 ms no POST. Ele executa
`wait.wasm` antes da validação de metadados. O bundle já inclui o módulo abaixo.
Para usar uma variante, coloque um arquivo chamado `wait.wasm` em **Arquivos →
No Meu iPhone → Vision Worker**. O runtime procura a versão local primeiro.

```wat
(module
  (import "env" "wait_ms" (func $wait_ms (param i32) (result i32)))
  (func (export "wait") (param i32)
    local.get 0
    call $wait_ms
    drop))
```

`env.wait_ms(i32) -> i32` retorna 0 ao completar a espera. O host limita
a soma das esperas ao valor pedido no cabeçalho e verifica o cancelamento em
intervalos de até 10 ms durante o sono. Ao cancelar, a chamada termina com erro
e interrompe o módulo. O `validate.wasm` continua usando sua própria ABI, sem
imports de host. Com análise instalada e sem regra de validação, o teste termina como
`wasm.status: "analyzed"` e registra os dois módulos. Sem análise nem regra,
termina como `"waited"`. A espera entra no orçamento como tempo adicional e
os jobs de teste ficam fora da calibração da EMA.

```bash
base=http://192.168.1.50:8085
id=$(uuidgen)
curl -sS -i -H "X-Job-ID: $id" -H 'X-Wasm-Wait-MS: 10000' \
  -H 'Content-Type: image/png' --data-binary @foto.png "$base/pipelines/run" &
job_request=$!

# Consulte até ver running ou queued antes de enviar o cancelamento.
curl -sS -i "$base/pipelines/jobs/$id"
curl -sS -i -X DELETE "$base/pipelines/jobs/$id"
wait "$job_request"
curl -sS -i "$base/pipelines/jobs/$id"
```

Para testar a FIFO, repita o POST com novos UUIDs enquanto o primeiro está
em espera e consulte o estado antes de cancelar um job pendente.

### Personalizar a tela OLED com `ui.wasm`

O IPA 0.3.0 (10) inclui o **HUD 2** em `bundle/ui.wasm`. Na ausência de módulo
dinâmico `ui`, uma cópia em `Documents/ui.wasm` tem prioridade; substitua a cópia antiga pelo
artefato `VisionWorker-Wasm/ui.wasm` ou remova-a para usar o módulo do IPA.
A tela **Rede** identifica origem, revisão e prefixo SHA-256 do módulo. Ausência,
trap, ABI/JSON inválido ou limites excedidos ativam a apresentação nativa com
motivo visível. Módulos antigos continuam válidos, mas Dados/Uso/Rede usam o
fallback atualizado quando o módulo não declara `hud_version`.

O cabeçalho nativo, presente nos seis painéis, separa disponibilidade, etapa
instrumentada, modelo no slot e quantidade aguardando. As etapas são leitura de
metadados, Wasm, validação, carga, preparo e inferência; `active_model` permanece
nulo até a carga real. O snapshot atualiza em até aproximadamente 500 ms enquanto
ocupado e 2 s ocioso. Nenhuma percentagem de progresso é inventada.

**Resumo** mostra último resultado com perfil/cache, recursos e contadores.
**Fila** agrupa modelo/steps, estado, ID curto e espera por job. **Acessos** mostra
quatro registros compactos por página; **Dados** preserva ID completo, tentativas,
eventos reais de cache e tempos fila/preparo/carga/inferência. Um expansor nativo
mantém pedido/metadados/análise completos. A consulta de Dados e páginas antigas
é ancorada por IDs: novas conclusões não mudam o registro em leitura, enquanto
estiver retido na janela de 64 jobs. Voltar à primeira página de Acessos retoma
a atualização ao vivo.

**Uso** identifica a média geral (sucessos sem espera de teste), o último perfil e
a EMA com perfil/steps e faixa de bytes. `cache_events` distingue `loaded`,
`reused` e `switched`, sem limiar arbitrário de tempo. Uma reutilização pode ter
`load_ms` positivo pela leitura/validação do manifest. Os tempos resumidos seguem
também para `recent_accesses`; etapas medidas antes de falhas são preservadas.
A duração total inclui fila. Sucesso usa `completed_jobs / (completed_jobs +
failed_jobs)`; `cancelled_jobs` é separado e `rejected_jobs` conta somente tentativas
recusadas na admissão do worker (incluindo ID duplicado), não erros de parsing
HTTP. Cancelamentos e recusas continuam fora da EMA e dos contadores de conclusão.

As sparklines distinguem zero, atividade positiva baixa e ausência de conclusão.
Tempo ocupado tem escala fixa 0–100%; latência mostra mín/máx e escala automática.
A janela usa timestamps reais, incluindo `interval_start_s`, sem fabricar pontos
após pausas. O gráfico de latência inclui somente conclusões elegíveis; um job
longo ainda em execução pode ocupar a FIFO sem produzir amostra de latência.

Fontes operacionais usam os estilos body/callout e respeitam Dynamic Type; os
controles têm alvos de pelo menos 44 pt. Fundo preto, margens de 18 pt e safe area
preservada. Na tela normal, Sleep/cancelamento ficam fora da rolagem. Em Sleep,
todo o bloco informativo se move e os controles fixos ficam ocultos; o toque global
acorda. Sleep/brilho/idle timer continuam no host. O renderer aceita oito linhas/quatro seções e entrada de 16 KiB. Se o
snapshot crescer, detalhes redundantes de acessos não selecionados são omitidos
somente no JSON Wasm; os oito resumos, detalhes selecionados e dados nativos
permanecem disponíveis. Excesso restante usa fallback com motivo explícito.

ABI com a memória linear exportada como `memory` e buffers UTF-8:

```text
alloc(size: i32) -> i32
render_ui(input_ptr: i32, input_len: i32) -> i64
```

`alloc` retorna espaço para o JSON de entrada. `render_ui` devolve
`(output_ptr << 32) | output_len` nos 64 bits. O host limita ponteiros/tamanhos,
entrada a 16 KiB, saída a 8 KiB e valida o JSON. A entrada contém `state`,
`ipv4`, `port`, `endpoint`, `listener_state`, `interface`, `ip_configuration`,
`port_configuration`, `thermal_state`, `available_memory_mb`, `queue_depth`,
`active_job`, `jobs`, `completed_jobs`, `failed_jobs`, `estimated_ms`,
`confidence`, `sleep_mode` (booleano), `app_version` (versão e build),
`server_message`, `ui_page` (`overview`, `queue`, `accesses`, `metadata`, `usage`, `network`),
`access_page` (0 ou 1 em Acessos, 0–7 em Dados), `avg_ms`,
`latency_samples`, `usage_series` (até 30 pontos) e até oito `recent_accesses`. Os campos são aditivos:
módulos antigos podem ignorá-los, sem mudar a ABI nem o schema de saída.
Cada acesso também inclui `request`, `image` e `analysis` quando disponíveis.
O exemplo Rust mostra `SYSTEM / AWAKE` ou `SYSTEM / SLEEP`; com hosts
antigos sem esse campo, preserva `SYSTEM / LIVE`. Cada acesso contém bytes, dimensões
quando disponíveis, estado/resultado, duração e módulos (`validate.wasm`,
`wait.wasm`, `analyze.wasm` ou `fallback`). `/health` inclui até 64 desses resumos; a UI recebe
os oito mais recentes. São metadados; bytes das imagens não são retidos.

A partir do build **0.3.0 (12)**, a tipografia dos títulos é declarada pelo
`ui.wasm` no campo opcional `typography`. O SwiftUI aplica os estilos recebidos;
para mudar a fonte depois desta atualização basta substituir o módulo Wasm:

```json
{"typography":{"title":{"text_style":"large_title","design":"monospaced","weight":"light","tracking":0},"page_title":{"text_style":"caption","design":"default","weight":"regular","tracking":3}}}
```

`title` controla o título operacional fixo; `page_title` o nome do painel e
`section_title` os cabeçalhos das seções. Campos ausentes mantêm o estilo nativo.
Estilos semânticos preservam Dynamic Type; desenhos aceitos são `default`,
`monospaced`, `rounded`, `serif`, pesos `light`, `regular`, `medium`, `semibold`,
`bold` e tracking finito entre -1 e 6 pt. Tipografia inválida aciona o fallback.
O módulo fornecido restaura o título monoespaçado leve e o espaçamento do título
pequeno. O build 10 não lê estes campos; esta atualização do IPA é necessária
uma vez para passar a controlar a fonte pelo Wasm.

A saída aceita `title`, `subtitle`, `sections` (até quatro; cada seção tem
`title` e `rows`) ou `rows` simples, com máximo total de oito linhas, e
`show_cancel_button`. Cada linha exige `label`, `value` e `tone`: `normal`,
`accent`, `warning` ou `muted`; textos têm limite de 80 caracteres. O campo `show_cancel_button` permanece aceito por compatibilidade; o host
mantém cancelamento acessível sempre que existe job ativo, independentemente
do layout Wasm, e executa a ação no worker nativo.

O exemplo `ios/VisionWorker/Examples/ui-transparent-hud.rs` renderiza o painel
selecionado pelo host, mantendo até oito linhas e quatro seções por página.
Para usar a navegação Wasm, compile a versão atual do exemplo; módulos anteriores
continuam válidos, mas podem ignorar a seleção de página. Com Rust e o target WebAssembly:

```bash
rustup target add wasm32-unknown-unknown
rustc --edition=2021 --target wasm32-unknown-unknown --crate-type=cdylib \
  -C opt-level=s -C panic=abort \
  ios/VisionWorker/Examples/ui-transparent-hud.rs -o ui.wasm
```

Copie `ui.wasm` para **Arquivos → No Meu iPhone → Vision Worker** para substituir o módulo do bundle. O exemplo
usa allocator próprio, não importa WASI, e usa os campos de estado recebidos.
O teto de brilho em 12% e a proteção completa em movimento são ativados pelo
**Sleep** ou após 120 s de inatividade; Sleep e idle timer permanecem no host.
Instale apenas módulos confiáveis: WasmKit limita tamanho e
memória, mas não interrompe um módulo que entre em loop infinito.

Há **1 job em execução + até 2 aguardando**, em FIFO. Temperatura `serious` ou
`critical` (ou desconhecida), ou menos de 512 MiB disponíveis, ativam `conserving`;
a recuperação requer ao menos 768 MiB e temperatura `nominal`/`fair`. Os recursos
são amostrados a cada 2 segundos, no health, na admissão e antes de cada job. Jobs
pendentes são recusados se a conservação começar; o job em execução pode terminar.

Conservação/fila cheia retornam **503** com `Retry-After` em segundos, por exemplo:

```json
{"error":{"code":"conserving","message":"Worker temporariamente indisponível."},"retry_after":5}
```

Outras respostas: `400` requisição vazia/inválida, `411` sem Content-Length,
`413` corpo acima de 12 MiB, `415` tipo de conteúdo inválido, `422` imagem não
reconhecida/falha de encoding ou inferência, `431` cabeçalhos acima de 16 KiB
e `501` encoder JXL indisponível. O servidor suporta `100-continue`,
fecha a conexão após cada resposta e rejeita chunked/pipelining. Limita conexões
admitidas a 12, upload a 15 s e espera de resposta a 60 s. Desconexão ou timeout
cancela o job associado: jobs na fila são removidos, e jobs ativos recebem
cancelamento cooperativo. O slot FIFO só avança quando o pipeline ativo termina.
Cancelamentos não afetam contadores concluídos/falhos nem a EMA. Não há retry
automático nem idempotência nesta fase. Use apenas em LAN confiável: não há
autenticação/TLS neste esqueleto e o listener não deve ser exposto à internet.


## Core ML: modelos opcionais e contrato ComfyEmbeddings

Sem `models`/`steps`, o endpoint preserva o pipeline de metadados/Wasm e não
materializa o bitmap. Com seleção, executa todos os steps no mesmo job FIFO:

```bash
curl --fail-with-body --max-time 60 -H 'Content-Type: image/jpeg' \
  --data-binary @foto.jpg \
  'http://192.168.1.50:8085/pipelines/run?models=siglip,dino,ccip,tagger&steps=siglip,dino,ccip,tags,rating'
curl --json '{"input_bytes":524288,"steps":["siglip","dino"]}' \
  http://192.168.1.50:8085/pipelines/estimate
```

No contrato de imagem crua, `models` e `steps` são parâmetros de query separados
por vírgula. Também podem ser listas no payload JSON ou campos de multipart,
conforme o contrato de `/pipelines/run` descrito acima. Aceita aliases `tagger`/`danbooru` (tags + rating)
e `tagging` (tags). `steps` explícitos restringem a execução: `models=tagger&steps=rating`
executa uma inferência Danbooru e só retorna ratings. Duplicatas são removidas;
steps desconhecidos, Qwen e Reranker recebem 400. Estes dois últimos permanecem locais.

Além de `image`, `request`, métricas e `wasm`, a resposta inclui:

```json
{
  "embeddings": {
    "siglip": {"model":"siglip-base-patch16-224","vector":[0.01]},
    "dino": {"model":"dinov2-base","vector":[0.01]},
    "ccip": {"model":"ccip-caformer_b36-24","vector":[0.01]}
  },
  "tags": [{"name":"blue_hair","confidence":0.91,"kind":"general","source":"danbooru"}],
  "ratings": [{"name":"general","score":0.98}],
  "executed_models": ["siglip","dino","ccip","danbooru"]
}
```

Os vetores acima estão abreviados: cada embedding real tem **768 valores finitos
normalizados em L2**. `tags` e `ratings` só existem quando solicitados. Danbooru
usa thresholds 0,35 geral e 0,85 personagens, limite 35, underscores preservados,
ordem decrescente estável e categorias general/artist/copyright/character/meta;
ratings são os scores de categoria 9, sem aplicar outro sigmoid. Os valores são
os defaults atuais do backend Python; customizações de thresholds não são
negociadas por este contrato. Os metadados preservam dimensões brutas, UTI,
orientação EXIF, frames e bytes originais. O tensor usa o primeiro frame com EXIF
aplicado, como o Python. Histórico nunca guarda imagem, vetores nem scores completos.

### Conversão e paridade

O conversor usa **os mesmos ONNX locais**, sem baixar/substituir pesos. O
`coremltools` moderno não importa ONNX diretamente: usamos ONNX especializado em
batch 1 → onnx2torch/TorchScript → ML Program Core ML float32. Para SigLIP
quantizado, a ponte mantém as operações de quantização dinâmica; diferenças
numéricas precisam passar pelo teste, não são presumidas equivalentes.
Veja a [API oficial de conversão](https://apple.github.io/coremltools/docs/source/coremltools.converters.convert.html).

Em macOS com Python 3.11 (o passo de previsão/paridade requer Core ML da Apple):

```bash
python3.11 -m venv .venv-coreml
.venv-coreml/bin/pip install -r tools/requirements-coreml.txt
.venv-coreml/bin/python tools/convert_models_coreml.py \
  --models-root /caminho/para/comfy_embeddings/priv/data/models \
  --models siglip dino ccip danbooru \
  --images foto.jpg orientada.jpg desenho.png \
  --output build/coreml-models
```

Use pelo menos três imagens representativas, incluindo JPEG, PNG, orientação e
proporções variadas. Não use somente ruído para certificar modelos de produção.
O script mede cada saída da ponte para diagnóstico e compara cada previsão Core ML
com ONNX Runtime: exige cosseno **>=0,999** para cada imagem e, no Danbooru,
erro absoluto máximo <=0,001. A ponte pode divergir (especialmente em quantização
dinâmica); somente a medição Core ML final pode certificar o pacote.
Gera `parity.json` com hashes ONNX/imagens e medições. Só gera `manifest.json`
instalável depois de passar a paridade Core ML real. Um erro invalida a
certificação anterior, retorna código não zero e deixa o modelo indisponível.
No Linux com os wheels suportados é possível preparar pacotes, mas eles ficam
**não verificados**, sem manifest; termine em macOS repetindo o comando com
`--verify-only`. Operadores/versões de ONNX não suportados falham explicitamente.
A opção `--compile` também gera `.mlmodelc` para o Mac atual; **não copie essa
compilação de macOS para iOS**. Copie o `.mlpackage`, compilado pelo iPhone no
carregamento, ou um `.mlmodelc` produzido para iOS. A Apple documenta esse
[ciclo de compilação](https://developer.apple.com/documentation/coreml/analyzing-a-core-ml-model-s-performance-in-xcode).

Sem Mac local, execute **Actions → Certify production Core ML models** em
`macos-15`. Informe a URL HTTPS e o SHA-256 de um manifest de entradas no formato
documentado em `tools/fetch_coreml_inputs.py`. Cada entrada fixa o hash do ONNX,
configuração/labels ou imagem; os caminhos começam em `models/` ou `images/`.
O workflow converte os quatro modelos em jobs independentes e publica
`coreml-certified-{role}` somente quando a previsão Core ML passa os limites.
Os artefatos `parity-{role}` também registram falhas. As entradas e os pesos
ficam fora do Git; nenhuma credencial ou URL pessoal é incorporada ao workflow.
`roles` permite selecionar um subconjunto. Com `verify_only`, inclua também os
arquivos de `packages/{role}/model.mlpackage/` no manifest: a conversão pode ser
preparada em Linux com mais RAM e somente a previsão/certificação roda no macOS.

**SigLIP quantizado permanece pendente.** A conversão já fixa
`compute_precision=ct.precision.FLOAT32`, inclusive nos intermediários, mas a
[medição macOS](https://github.com/barrosnasc/ios-vision-worker/actions/runs/46152377489)
encontrou cosseno 0,997229591, abaixo de 0,999. FP32 não resolveu as diferenças
da ponte com quantização dinâmica; esse pacote não tem manifest instalável.

Perfis de entrada correspondentes ao Python:

| Modelo | Entrada | Pré-processamento |
| --- | --- | --- |
| SigLIP | 1×3×224×224 NCHW | RGB, Lanczos, /255, mean/std 0,5 |
| DINOv2 | 1×3×672×672 NCHW | RGB, Lanczos, ImageNet mean/std; primeiros 768 valores da última saída |
| CCIP | 1×3×384×384 NCHW | RGB, Lanczos, mean/std CLIP do backend |
| Danbooru | 1×448×448×3 NHWC | JPEG draft 2/4/8, EXIF, quadrado branco central, Lanczos, BGR 0–255 |

O host implementa Lanczos-3 antialias com arredondamento inteiro de 22 bits por
passagem e testes contra pixels Pillow. Decodificadores ImageIO e Pillow/libjpeg
podem divergir em JPEG e alpha premultiplicado. O host lê canais diretamente,
sem CGContext nem conversão ICC, e recusa representações não RGB/grayscale de 8 bits (como CMYK
ou HDR) com 422 `unsupported_pixel_format`, permitindo fallback local. Ainda assim, a paridade de
conversão mede **o mesmo tensor Python**, não certifica sozinha o decode iOS.
Valide também embeddings de imagens reais no aparelho contra o backend antes de
habilitar um step em produção. Imagens acima de 40 MP ou lado decodificado >6324
são recusadas na inferência para limitar memória; metadados continuam disponíveis.

### Copiar e ativar

Copie cada pasta completa pelo app Arquivos para **No Meu iPhone → Vision Worker**:

```text
models/
  siglip/manifest.json
  siglip/model.mlpackage/...
  dino/manifest.json
  dino/model.mlpackage/...
  ccip/manifest.json
  ccip/model.mlpackage/...
  danbooru/manifest.json       # inclui labels/categorias do selected_tags.csv
  danbooru/model.mlpackage/...
```

Pacotes são diretórios: transfira um ZIP, extraia em Arquivos e mova `models`
para o Documents do app. Pare o app antes de substituir pesos/manifest de um
modelo em cache. O runner mantém modelos pesados exclusivos e admite coexistência
dos roles YOLO leves conforme o orçamento,
compila/carrega fora da main thread e publica `active_model` real. Background,
aviso de memória ou conservação liberam o cache; uma previsão já iniciada termina
antes de liberar a FIFO. O teto de planejamento de 4,5 GB não garante RAM.

Modelo ausente retorna **503 `model_missing`** + `Retry-After`; manifest sem
paridade ou tensor/saída incompatível retorna 422. Metadados já lidos e o motivo
ficam no histórico. Nenhum embedding de fallback é inventado, e o job seguinte
continua normalmente. `request.models`/`request.steps`, `executed_models`, tipo,
bytes, dimensões, estado e duração aparecem no HTTP e nos painéis Dados/Fila;
`active_model` também segue para o HUD Wasm. `avg_ms` (últimos 64 sucessos sem
wait), EMA por perfil/steps e a série de ocupação/latência alimentam o painel Uso
já existente. Ocupação mede a FIFO, não CPU/GPU.

No ambiente que inicia ComfyEmbeddings, habilite apenas steps já validados:

```bash
export VISION_WORKER_BASE_URL=http://192.168.1.50:8085
export VISION_WORKER_STEPS=siglip,dino,ccip,tags,rating
export VISION_WORKER_AUXILIARY_TIMEOUT_MS=2000
```

Reinicie ComfyEmbeddings para reler `runtime.exs`. A allowlist vazia mantém tudo
local; o cliente é fail-open em erro/timeout/fila ocupada. Ajuste o orçamento
auxiliar após medir os tempos reais (carga fria pode exceder 2 s); o HTTP do
telefone mantém seu timeout máximo de 60 s. Qwen/Reranker não são encaminhados.

### Testes Core ML

O CI gera um **modelo minúsculo apenas para testes**, mede sua paridade com
ONNX Runtime no Mac e o inclui somente no bundle XCTest. O teste iOS executa
`MLModel.prediction`, valida envelope, métricas, descarregamento, metadados/HUD
e recuperação após modelo ausente. Isso não certifica os pesos de produção.
Para preparar os mesmos fixtures em macOS antes de `xcodebuild test`:

```bash
.venv-coreml/bin/python tools/test_coreml_tools.py
.venv-coreml/bin/python tools/generate_coreml_test_fixture.py ios/VisionWorker/Tests/Fixtures
.venv-coreml/bin/python tools/generate_yolo_test_fixture.py ios/VisionWorker/Tests/Fixtures
```

Pacotes, fixtures, ONNX, relatórios locais e pesos não entram no Git nem no IPA
principal. O build sem modelos continua utilizável para metadados/Wasm.


## YOLO11: detecção opcional no cache Core ML

Instale `model.mlpackage` (ou `model.mlmodelc` compilado para iPhone),
`metadata.json` e `labels.json` de cada role de `build/coreml-models/<role>/`
em `Documents/models/<role>/`. Roles: `yolo11n` (COCO-80), `vehicle_full`
(car, motorcycle, bus, truck) e `plate_full3` (plate). Os pesos não entram no IPA.
Veja o [pipeline de conversão e paridade](tools/README-yolo-coreml.md).

YOLO aceita execução experimental com `coreml_verified=false`; esse campo é
preservado do metadata fornecido pelo operador, sem converter a simulação Linux
em certificação. `model_status` diferencia `verified`,
`unverified_simulation_passed` e `unverified_simulation_failed`. Atualmente o
COCO reprovou no gate FP16 e os outros dois passaram apenas na simulação Linux.
Os manifests de embeddings continuam exigindo a paridade certificada anterior.

`GET /health` anuncia `yolo`/`yolo11` e os três roles em `supported_steps`,
mais `yolo_models` com `installed`, `status`, `coreml_verified`,
`simulation_passed` e `class_names`. `model_observation` mostra status,
certificação e `compute_units` do slot realmente carregado. Catálogo lê apenas
arquivos pequenos numa fila separada; não compila modelos nem espera a prediction.
`supports_cancel`, `active_model` e os demais campos anteriores permanecem.

```bash
WORKER='http://192.168.1.50:8085'
JOB_ID=$(python3 -c 'import uuid; print(uuid.uuid4())')
curl --fail-with-body --max-time 60 -H 'Content-Type: image/jpeg' \
  -H "X-Job-ID: $JOB_ID" --data-binary @foto.jpg \
  "$WORKER/pipelines/run?models=vehicle_full&steps=yolo&conf_threshold=0.25&iou_threshold=0.45&compute_units=cpu_only"
curl -X POST "$WORKER/jobs/$JOB_ID/cancel"
```

Também aceita `model_role=plate_full3` em vez de `models`. `steps=yolo`/`yolo11`
usa o role YOLO selecionado em models; sem models usa yolo11n. Um job aceita um
único role de detecção, opcionalmente combinado com embeddings/thumbnail. JSON
(`image_base64`) e multipart (`image`/`file`) aceitam `model_role`,
`conf_threshold`, `iou_threshold`, `class_agnostic`, `compute_units`,
`fallback_cpu` e `job_id` com as mesmas regras de duplicatas/UUID da 0.3.4.
Limiar deve ser finito entre 0 e 1; defaults 0.25/0.45. NMS é por classe,
argmax por anchor e até 300 detecções, ordenadas por score e anchor para empates.
`class_agnostic=true` habilita supressão entre classes.

Resposta acrescenta `detections` com `label`, `class_id`, `confidence`,
`bbox_norm` e `bbox_px` (objetos x/y/width/height), `model_role`,
`coreml_verified`, `model_status`, `letterbox` e `cache_events`.
`letterbox.width/height` são as dimensões originais **após orientação EXIF**;
as caixas usam esse mesmo referencial. `image.width/height/orientation` mantêm
os metadados codificados anteriores. `letterbox` registra escala, dimensões
redimensionadas, padding esquerdo/superior; caixas são recortadas à imagem.
`timings` inclui `decode_ms`, `inference_ms`, `postprocess_ms`, `total_ms` e
`load_ms`; `infer_ms` continua como alias anterior. Total inclui espera na FIFO.
Os históricos guardam somente pedidos, modelos e medições, sem caixas/vetores.

O tensor float32 RGB NCHW [1,3,640,640] usa letterbox centralizado, padding 114,
bilinear e escala 1/255. O sampling bilinear Swift e o decode ImageIO ainda
precisam ser comparados com os kernels OpenCV/Pillow em imagens reais no iPhone;
nenhum resultado dos modelos sintéticos de XCTest certifica pesos de produção.

YOLO usa `cpu_only` por padrão. `compute_units` aceita `cpu_gpu`, `cpu_ne` ou
`all` como opções experimentais explícitas. `fallback_cpu=true` (default) tenta
CPU após erro recuperável de carga/prediction; não recupera crash do processo,
travamento de driver ou jetsam. Um fallback também libera o slot anterior antes
de recarregar. Mudanças de backend recarregam o role; embeddings continuam exclusivos,
com eventos `loaded`/`reused`/`switched`, backend efetivo e `fallback_cpu`.
Aviso de memória/background/conservação liberam o modelo após a operação nativa
sair; cancelamento não força interrupção de uma prediction síncrona nem libera
capacidade da FIFO antes da saída. A memória disponível e o footprint do processo
são reavaliados entre etapas, com teto de planejamento de 4,5 GB; iOS pode impor
um limite inferior. Estimativas isolam role, backend e opções de detecção.

### Cache do codec no CI iOS

O workflow `build-ios-ipa.yml` mantém um cache separado do Swift/DerivedData para
`VisionWorkerJXL.xcframework`, biblioteca estática do host e testes Rust do codec.
A chave exata inclui fontes/headers, Cargo.toml/lock (versões e flags), scripts de
build/validação, arquitetura, Rust, CMake, versão/build dos SDKs e Xcode/Clang.
Alterar qualquer insumo invalida o cache; para forçar uma reconstrução, incremente
`jxl-artifacts-v1` no workflow ou remova a entrada correspondente em Actions.
Não há restore por prefixo para binários de outra toolchain.

Em cache hit, `build-jxl.sh ... --verify-only` confere SHA-256 de todos os
arquivos e os slices device arm64/simulator arm64+x86_64, repete os testes Rust e
recompila/executa o teste C ABI contra a biblioteca restaurada. Os XCTests JXL
continuam exercitando o slice do simulador, e o Release liga o slice do iPhone.
O cache não inclui scratch de Cargo/CMake; um hit não chama Cargo/CMake nem
remove/recria o framework. Cache miss mantém o build completo e salva somente
após os testes do codec passarem. O resumo do job registra `cache_hit` e segundos
de build/verificação; compare também a duração de restore/save ao medir o ganho.
Caches de feature branches têm escopo próprio; o primeiro build na main pode
precisar criá-lo novamente, conforme as [regras do GitHub](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching).


Medição em `macos-15`: o [baseline anterior](https://github.com/barrosnasc/ios-vision-worker/actions/runs/46207220650)
levou 8 min 50 s na etapa do codec. A [construção fria com o cache novo](https://github.com/barrosnasc/ios-vision-worker/actions/runs/46326277322)
levou 9 min 34 s; o [run com restore](https://github.com/barrosnasc/ios-vision-worker/actions/runs/46328206905)
levou 8 s identificando a toolchain, 4 s restaurando e 2 s verificando/testando
(total de 14 s para esse caminho). Ambos os runs novos passaram os 100 XCTests e
Release. O ganho é de cache quente; mudanças nos insumos continuam exigindo build.

## Previews OLED e observação do slot

Em **Rede → Preferências do app**, ative **Preview de imagens em RAM**
(desativado por padrão). A preferência persiste em UserDefaults; as imagens e
caixas não. O buffer retém no máximo oito miniaturas dos oito acessos recentes,
orientadas pelo EXIF, de até **256 × 256 px RGBA8** (até ~2 MiB de pixels no total).
A geração ocorre fora da main thread, sem gravação de imagem em disco. Não é
retroativa: ative antes de enviar novos jobs. Falhas com imagem decodificável
também podem ter preview; cancelamentos não produzem novas miniaturas.
Desativar a opção ou receber aviso de memória limpa o buffer imediatamente e
invalida capturas em andamento. O histórico textual de 64 acessos continua
independente e nunca armazena os bytes da imagem.

**Acessos** mostra miniaturas junto aos resumos; **Dados** amplia a miniatura
selecionada. Para YOLO há o toggle **Caixas YOLO: on/off**, com coordenadas
normalizadas da imagem orientada. A ampliação usa a miniatura, sem reter a foto
original. Estes controles, o catálogo e o Sleep pertencem ao host SwiftUI,
funcionando com `ui.wasm` e com fallback nativo.

**Rede** lista `vehicle_full`, `plate_full3` e `yolo11n`, instalação, resumo de
classes, `coreml_verified` e destaque do modelo realmente carregado.
**Resumo/Uso** mostram cargas frias, trocas de identidade e duração da última
carga bem-sucedida (incluindo compilação, quando necessária). Reutilização não
conta como carga fria; recarga do mesmo modelo conta como carga, sem troca de
identidade. Quatro trocas seguidas sem reutilização exibem aviso de possível
thrashing. As métricas da sessão ficam em `/health` →
`model_observation.slot_metrics`: `switches`, `cold_loads`,
`consecutive_switches`, `last_cold_load_ms`. Modelos leves podem coexistir conforme o orçamento descrito abaixo; modelos
pesados continuam exclusivos. O teto de planejamento do processo continua ~4,5 GB.

`active_model` permanece JSON **null** enquanto vazio. O campo aditivo
`cancellation_requests` conta cancelamentos finalizados mais o ativo com
cancelamento solicitado; `cancelled_jobs` conta somente finalizados. A solicitação
não libera o slot/FIFO até o pipeline sair. A ação nativa atualiza seu snapshot
assim que o worker confirma a solicitação.

A suíte contém **137 XCTests** (os 100 originais, 17 de OLED/previews e 20 de cache/WebSocket); o gate do CI
exige pelo menos 137 testes sem falhas, seguido do build Release iOS 18.0 sem
assinatura. Parsing Swift no Linux não comprova typecheck, XCTest ou build iOS.

## Pipeline CI: caches e diagnóstico de falhas

O workflow separa validação portátil, Wasm, codec Rust/JXL e build Apple em quatro
jobs. Os dois jobs Apple usam `macos-15` por padrão. Em **Run workflow**, a opção `macos_runner` permite
escolher `macos-15-intel` quando o pool ARM estiver sem capacidade. Ambos usam
macOS 15 e geram o mesmo alvo iPhone arm64; caches binários permanecem separados
por arquitetura/toolchain. O fallback é escolhido explicitamente e não oculta falhas de teste. No job Apple, preparação, resolução de dependências,
boot do simulador, compilação do XCTest, execução, verificação do total de testes,
Release e empacotamento aparecem como etapas distintas. A configuração do app
não adiciona assinatura, secrets nem extensões.

O job Apple de build tem limite de 60 minutos, incluindo o encerramento do runner;
o boot do simulador tem limite próprio de 10 minutos. No fallback Intel, um boot
frio pode consumir vários minutos, além das compilações Debug e Release.

Caches independentes retêm downloads Homebrew, toolchains Rust por OS/arquitetura,
fontes Cargo, intermediários Wasm, downloads pip, fixtures sintéticas verificadas,
XCFramework JXL testado e fontes SwiftPM. Chaves de artefatos Apple incluem o
fingerprint de Xcode/SDK/compiladores e os arquivos que os produzem. As fixtures
usam chave exata de toolchain, requisitos Python e scripts de geração/paridade;
mesmo com cache, os testes Python de contrato e os 137 XCTests continuam obrigatórios.
Os caches do job Apple são salvos logo após cada preparação bem-sucedida, antes
que uma falha de compilação impeça seu reaproveitamento.

**DerivedData não é persistido entre runs.** Em uma falha da versão 0.5.0 (19),
o cache antigo restaurou `SwiftShims.pcm` com timestamps de outra imagem do SDK,
causando `module.modulemap has been modified ... mtime changed`. Acrescentar fontes
a essa chave não resolveria a invalidação por SDK; a pipeline deixa o Xcode gerar
novos PCM/PCH, ModuleCache e SDKStatCaches em cada runner. Debug/teste e Release
usam diretórios distintos dentro da mesma execução.

O artefato `VisionWorker-CI-<tentativa>` é enviado com `always()`, incluindo logs
de resolução, codec, compilação, XCTest/Release e o `.xcresult` quando produzido.
O resumo da execução informa hits de cada cache. Os módulos Wasm permanecem
baixáveis mesmo se o job Apple falhar; o IPA só é publicado depois de todos os gates.

### Rust/JXL isolado e navegação OLED (0.5.1)

A preparação Rust/JXL agora tem job `codec`, timeout e diagnóstico independentes.
Ele roda os testes Rust/C inclusive em cache hit e publica `VisionWorker-JXL`,
um arquivo tar com XCFramework, testes de host, checksums e identificação da
toolchain. O job Swift baixa esse artefato, restaura a permissão executável,
compara Xcode/SDK/arquitetura com o produtor e verifica os checksums e os testes
de host antes de gerar o projeto. Rust e CMake deixam de ser instalados no job Swift.
O artefato `VisionWorker-JXL-CI-<tentativa>` preserva os logs do codec em falhas.

Na interface normal, o último layout da mesma página permanece enquanto o Wasm
calcula sua atualização; a telemetria não alterna mais fontes/layouts nativo e
Wasm a cada amostragem. Cabeçalho e rodapé ficam ancorados, com espaço estável
para a atividade. O movimento continua exclusivo do protetor de tela Sleep.

Cada cartão de **Acessos** abre **Dados** pelo UUID completo. O preview fica no
início da página de Dados, com proporção explícita e seleção estável enquanto
outros jobs concluem quando um cartão foi selecionado. Ao abrir Dados pela aba,
a página acompanha o acesso mais recente; funciona também antes de chegar a
primeira requisição. Abrir um cartão ou paginar para trás fixa a seleção para
inspeção. O botão Recentes retoma o acompanhamento das novas imagens nas duas
abas. Voltar para Acessos também acompanha os acessos recentes. Se o preview sair do buffer de oito imagens ou for liberado por pressão
de memória, Dados informa a ausência em vez de exibir outra imagem.

A utility task apenas prepara o preview. O worker publica a miniatura e o resumo
do acesso juntos, sem await entre eles; cancelar um job pendente não pode mais
podar um preview cujo job ativo ainda não entrou no histórico. A geração do buffer
continua invalidando capturas antigas ao desativar a preferência ou limpar a RAM.

## Cache Core ML e WebSocket binário v1

`GET /health` e `POST /pipelines/run` preservam o contrato existente. O mesmo
`WorkerService` serial e o mesmo `CoreMLRunner` atendem HTTP e WebSocket: nunca há
duas inferências simultâneas. Nenhum vetor ou imagem entra no histórico textual.

O cache permite residentes `yolo11n`, `vehicle_full` e `plate_full3`, com uma
reserva de planejamento conservadora de **256 MiB por modelo leve**, limitada a
**768 MiB** no conjunto leve. Isso não é medição do consumo, nem conversão dos
~5,4 MB em disco para RAM. Carregar `siglip`, `dino`, `ccip` ou `danbooru` despeja
todos os residentes; carregar um leve despeja qualquer pesado. Cada carga também
revalida a memória disponível e o teto do processo de 4.500.000.000 bytes, além da
margem para bitmaps. Esse teto não é memória garantida pelo iOS. Background,
conservação, aviso de memória e liberação explícita limpam todos os residentes.

`active_model` continua sendo o último modelo selecionado realmente carregado,
ou `null`. Campos aditivos de `/health`:

```json
{
  "active_models": ["plate_full3", "vehicle_full"],
  "cache_memory_budget_mb": 768,
  "supports_ws_stream": true,
  "ws_endpoint": "/ws/stream",
  "ws_protocol_version": 1,
  "ws_max_frame_bytes": 8388608
}
```

`cache_memory_budget_mb` descreve a reserva do conjunto **leve**, em MiB; não é
limite de tamanho dos embeddings exclusivos. As métricas existentes de cargas
frias/trocas/reutilização permanecem. `model_observation.eviction_events` registra
os últimos 64 despejos (`disposition: "evicted"`), separadamente dos eventos por
inferência, preservando a sequência histórica de `loaded`/`switched`/`reused`.
Alternar entre dois residentes leves produz `reused`, sem nova carga fria.

### Conexão e configuração

Conecte a `ws://IP_DO_IPHONE:8085/ws/stream`. O listener faz upgrade [RFC 6455](https://www.rfc-editor.org/rfc/rfc6455.html) na
mesma porta HTTP, com [`TCP_NODELAY`](https://developer.apple.com/documentation/network/nwprotocoltcp/options/nodelay). O transporte aceita mensagens fragmentadas,
exige máscara do cliente e não negocia compressão. Um proxy externo pode terminar
TLS para `wss://`; o app continua destinado à LAN confiável, sem autenticação.
O limite de 12 conexões é compartilhado com HTTP.

A primeira mensagem deve ser texto JSON (até 16 KiB):

```json
{"type":"configure","mode":"latest","model_role":"vehicle_full","cascade_role":"plate_full3","conf_threshold":0.25,"iou_threshold":0.45,"max_in_flight":2}
```

Roles principais: `vehicle_full`, `plate_full3`, `yolo11n`, `siglip`, `dino`,
`ccip`. `cascade_role` é opcional e permitido apenas entre roles YOLO. Embeddings
usam o mesmo pré-processamento e vetor L2 de 768 floats do HTTP. `max_in_flight`
deve ser 1 ou 2; 1 desativa o prefetch. Não se reconfigura uma sessão pronta:
abra outra conexão para mudar o role ou modo.

```json
{"type":"ready","session_id":"UUID","mode":"latest","credits":2,"active_models":[]}
```

`ready` informa os residentes atuais; a carga continua sob demanda no primeiro
frame, como no HTTP. Modelos ausentes geram erro explícito, sem inferência fictícia.

### Mensagens binárias do cliente

Uma mensagem WebSocket binária contém cabeçalho de **24 bytes**, metadados e a
imagem. Todos os inteiros são unsigned e **Big-Endian**. O limite de 8.388.608
bytes inclui cabeçalho e metadados, inclusive após remontar fragmentos RFC 6455.

| Offset | Bytes | Campo |
| --- | ---: | --- |
| 0 | 1 | `version = 1` |
| 1 | 1 | `msg_type`: 1 imagem, 2 cancelar |
| 2 | 1 | `flags`: bit 0 latest, bit 1 incluir `bbox_px`, bit 2 já em letterbox |
| 3 | 1 | `format`: 1 JPEG, 2 PNG, 3 HEIC, 4 RGB888 |
| 4 | 8 | `frame_id` |
| 12 | 8 | `sent_at_ms`, ecoado sem alteração |
| 20 | 2 | `meta_len` |
| 22 | 2 | `reserved = 0` |
| 24 | `meta_len` | objeto JSON UTF-8 opcional |
| 24 + `meta_len` | restante | imagem crua, sem Base64/multipart |

O JSON opcional aceita `conf_threshold` e `iou_threshold` por frame. RGB888
exige exatamente 640×640×3 bytes, RGB intercalado. Letterbox exige imagem 640×640,
orientação EXIF 1; suas caixas referem-se a esse canvas, sem inventar geometria da
imagem original anterior ao letterbox. Os bits restantes e formatos desconhecidos
são rejeitados. Cancelamento usa o mesmo cabeçalho, com `msg_type=2`, o ID alvo,
formato válido e **sem metadados nem imagem**. IDs devem ser únicos entre os frames
em execução/espera da sessão; `UInt64` acima de 2^53 exige cuidado em clientes JS.

### Fila, respostas e cancelamento

Em `latest`, com capacidade 2, há um ativo e um pendente. A chegada de outro
substitui o pendente imediatamente e incrementa `dropped_since_last`. O modo da
sessão determina essa política; o bit 0 é uma indicação redundante em `latest`.
O ativo nunca é interrompido por substituição. Frames descartados não são jobs
admitidos e não entram nos contadores/EMA.

Em `fifo`, envie somente enquanto houver créditos. Cada imagem consome um crédito;
uma resposta publica o número **absoluto** de slots livres da sessão. A capacidade
máxima é 2 (ativo + prefetch). Excedê-la gera `no_credits`, sem reter a imagem.
Em `latest`, substituições são permitidas com créditos zero quando existe prefetch.
O prefetch fica na sessão; só o ativo é submetido à FIFO global do worker, junto
com os jobs HTTP. A fila global ainda pode recusar carga com erro recuperável.

YOLO retorna texto JSON compacto:

```json
{"type":"result","frame_id":42,"sent_at_ms":1700000000000,"credits":1,"dropped_since_last":1,"model_role":"vehicle_full","detections":[],"cascade_detections":[],"timings":{"queue_ms":2.1,"decode_ms":3.2,"inference_ms":8.4,"postprocess_ms":0.8,"total_ms":15.5}}
```

Tempos acima são apenas um exemplo de formato, não benchmark. A cascata recorta
cada detecção principal da imagem orientada, executa o segundo role serialmente
no **mesmo job**, e retorna `cascade_detections` com `parent_index` e `detections`.
As caixas filhas são remapeadas à imagem principal; `bbox_norm` sempre é enviado,
`bbox_px` somente com bit 1. Os dois modelos leves permanecem quentes entre frames.
Não há OCR de caracteres: essa cascata detecta veículos/placas.

Embeddings retornam `embedding: [float, ...]`, com os mesmos IDs, créditos e
`timings`. v1 envia floats numericamente em JSON; não negocia saída binária de
embeddings. `queue_ms` inclui a espera no prefetch e na FIFO global; `total_ms`
mede a partir da recepção do frame até a montagem da resposta, sem tempo de rede.

```json
{"type":"error","frame_id":42,"code":"conserving_resources","retryable":true,"credits":2,"dropped_since_last":0}
```

Erros de aplicação (configuração/frame inválido, ausência de modelo, conservação,
fila cheia e cancelamento) preservam a conexão. Erros de framing RFC 6455 fecham
com 1002. O servidor envia Ping a cada 15 s e exige o Pong correspondente até o
próximo heartbeat. Bibliotecas WebSocket normalmente respondem automaticamente.
O cliente lento tem buffer de saída limitado a 1 MiB; exceder esse limite encerra
a conexão e cancela sua sessão.

Cancelar o pendente libera o crédito imediatamente; cancelar o ativo solicita
cancelamento cooperativo e só devolve seu crédito depois de sair do pipeline.
A desconexão descarta o prefetch e cancela o ativo sem liberar a inferência antes
de sua saída. O cache compartilhado permanece disponível para outros clientes.
Background cancela as conexões e os jobs por meio do lifecycle existente.

Exemplo Python (`pip install websockets` no ambiente do cliente):

```python
import asyncio, json, struct, time
from pathlib import Path
import websockets

async def main():
    async with websockets.connect("ws://192.168.1.10:8085/ws/stream",
                                  max_size=8388608) as ws:
        await ws.send(json.dumps({"type": "configure", "mode": "fifo",
                                  "model_role": "siglip", "max_in_flight": 2}))
        ready = json.loads(await ws.recv())
        assert ready["type"] == "ready"
        header = struct.pack(">BBBBQQHH", 1, 1, 0, 1, 42,
                             time.time_ns() // 1_000_000, 0, 0)
        await ws.send(header + Path("foto.jpg").read_bytes())
        print(json.loads(await ws.recv()))

asyncio.run(main())
```

Foram acrescentados 20 XCTests de protocolo, sessão, residência, cascata e
conexão real com URLSessionWebSocketTask em loopback,
preservando os 117 existentes (137 no total). O gate macOS exige todos antes do
Release sem assinatura. Testes portáveis com dependências Apple substituídas
não comprovam comportamento do Network.framework/Core ML no iPhone; a paridade
de produção continua dependendo de medições reais no dispositivo.

### Modelos Core ML dinâmicos via LAN

O endpoint `PUT /models/<role>` recebe o ZIP como corpo binário e o cabeçalho
`X-Model-Metadata` como JSON em uma única linha. O SHA-256 é calculado sobre o
ZIP inteiro. O servidor compila o pacote no aparelho, espera o job ativo terminar
antes de iniciar e suspende o despacho de novos jobs durante a operação. A geração
anterior permanece disponível para rollback. O limite atual é **12 MiB para o ZIP**;
pacotes maiores são recusados pelo servidor HTTP.

Para preservar os contratos de pré-processamento e validação existentes, coloque
os arquivos auxiliares na raiz do ZIP ao lado de `model.mlpackage`: para YOLO,
`metadata.json` e `labels.json` gerados junto do modelo; para embeddings,
`manifest.json` certificado por paridade ONNX/Core ML >= 0,999. O upload rejeita
arquivos auxiliares ausentes ou incompatíveis antes de promover o pacote. Os embeddings continuam restritos aos perfis existentes
`siglip`, `dino` e `ccip`; novos YOLOs precisam seguir o contrato de tensor 640×640,
saída de 8400 candidatos e até 80 classes. O registro não certifica os pesos.

Exemplo no Linux, executado no diretório que contém `model.mlpackage`,
`metadata.json` e `labels.json` do `vehicle_full`:

```sh
WORKER=http://192.168.1.10:8085
ROLE=vehicle_full
zip -qr model-upload.zip model.mlpackage metadata.json labels.json
SHA=$(sha256sum model-upload.zip | cut -d ' ' -f 1)
META=$(python3 -c 'import json,sys; print(json.dumps({"role":sys.argv[1],"kind":"yolo","weight_class":"light","sha256":sys.argv[2]},separators=(",", ":")))' "$ROLE" "$SHA")
curl --fail-with-body -X PUT "$WORKER/models/$ROLE" \
  -H 'Content-Type: application/zip' -H "X-Model-Metadata: $META" \
  --data-binary @model-upload.zip
curl --fail-with-body "$WORKER/models"
curl --fail-with-body -X POST "$WORKER/models/$ROLE/rollback"
curl --fail-with-body -X DELETE "$WORKER/models/$ROLE"
```

Para embeddings, substitua os arquivos auxiliares por `manifest.json` e use
`"kind":"embedding","weight_class":"heavy"`. A compilação pode ser recusada
com `503 conserving_resources` sob pressão térmica ou de memória. Como o worker
é destinado a uma LAN confiável, essas rotas não incluem autenticação nem TLS.

## Backends de modelos por manifesto: GGUF/llama.cpp

O app descobre `Documents/models/<role>/profile.json` em uma fila de catálogo
fora da main thread. Não existe lista de nomes GGUF no Swift/C++: modelo,
dimensão, hashes, arquivos, prompt, pooling, CPU/Metal, contexto, threads,
pré-processamento e reserva de memória são dados do perfil. `/models` lista os
roles e `/health.supported_steps` anuncia os passos. Um pacote compatível novo
não exige recompilar o IPA. Arquiteturas, modalidades ou receitas ainda não
implementadas no backend exigem suporte explícito; um manifesto não transforma
pesos arbitrários em modelos compatíveis.

O backend `llama.cpp` está fixado em
`88aaf325a7026ac1127d0897394b0a3d6413dc2a`, com libmtmd compilada pelo CI para
iPhone/simulador. A chamada é nativa no mesmo app, sem processo auxiliar.
`kind=gguf_embedding` aceita linguagem + projetor de visão, saída de 1–8192
componentes, pooling last/mean/cls e a receita `rgb_bicubic_patch_v1`. A assinatura
real de saída deve coincidir com o manifesto. As capacidades efetivas também
dependem da arquitetura suportada pelo llama.cpp/mtmd fixado. Perfis incompatíveis,
pesos ausentes, hashes divergentes ou falhas de execução retornam erro explícito;
não há troca automática por outro modelo ou espaço vetorial.

Instale os dois pesos e publique `profile.json` por último. O instalador opcional
usa `pymobiledevice3`, verifica SHA-256 local e transfere via AFC para um app já
instalado; informe o bundle ID real após assinatura do AltStore:

```sh
python tools/install_gguf_profile.py \
  --profile tools/models/wemm/profile.json --source /diretorio/dos/gguf \
  --bundle-id ID_REAL_DO_APP
```

O endpoint ZIP `/models/<role>` continua dedicado a Core ML e limitado a 12 MiB;
GGUF usa a instalação de arquivos no Documents. Não envie pesos GGUF por esse
endpoint. A descoberta não carrega pesos. A carga verifica os arquivos por
leitura incremental e SHA-256, em fila utility. Copie uma variante diferente
para outro role; não substitua arquivos de um modelo carregado.

O cache GGUF é pesado e exclusivo com os residentes Core ML. Cancelamento e
invalidação sinalizam a operação nativa e aguardam sua saída; etapas do encoder
visual podem terminar antes de observar o cancelamento. A FIFO nunca é liberada
antecipadamente. O host revalida recursos antes da carga/preparo/inferência;
o teto de processo continua sujeito ao iOS. A reserva do perfil não é uma
medição de RAM. Histórico não guarda vetores, pixels ou os pesos.

A EMA inclui o digest do perfil, isolando variantes, parâmetros e backends.
`active_model` só muda após carga real. `model_status=gguf_device_unverified`
identifica ausência de certificação no aparelho; `coreml_verified` não certifica
GGUF. CPU/Metal vêm do perfil, sem fallback silencioso.

### Primeiro pacote: WeMM Omni 0.9B

O perfil em `tools/models/wemm/profile.json` fixa os mesmos GGUF oficiais do
cliente Elixir: `language-Q8_0.gguf` (1.268.517.216 bytes) e `mmproj.gguf`
(204.986.688 bytes, F16), revisão
`ebd81b29209c4f40755ba8e252d88ac9ac1585c7`. O vetor completo tem 1024 dimensões,
normalizado por L2. O prompt, EOS especial e pooling last preservam o contrato
GGUF. A receita segue o helper Pillow do cliente: RGB, bicúbico, múltiplos de
32, 64–8192 tokens visuais e **sem transposição EXIF** nesse perfil. O decoder
ImageIO foi comparado no iPhone com imagens reais; a diferença de JPEG descrita
abaixo impede afirmar paridade geral com Pillow.

```sh
curl --fail-with-body -H 'Content-Type: image/jpeg' --data-binary @foto.jpg \
  'http://IP_DO_IPHONE:8085/pipelines/run?models=wemm&steps=wemm'
```

A resposta usa `embeddings.wemm.model=wemm-embedding-omni-0.9b-q8_0`, vetor
1024d, `executed_models`, medições reais e eventos do cache. Estimativa e jobs
usam as rotas existentes. WebSocket também aceita o role descoberto no configure.
A integração inicial processa imagens; texto/áudio/vídeo não são novos tipos de
job neste backend.

| Variante oficial | Formato/runtime de referência | Relação com o iPhone |
| --- | --- | --- |
| BF16 original | Safetensors, Transformers/PyTorch | Não é um pacote Core ML; requer conversão e validação próprias para outro backend |
| FP8 | Safetensors, FFN E4M3FN com escalas e operações CUDA FP8 | O runtime oficial exige GPU CUDA compatível; não é carregado diretamente pelo iOS |
| GGUF Q8_0 | llama.cpp, linguagem quantizada e projetor F16 | Backend nativo integrado neste app; pesos são externos |

Fontes: [BF16](https://huggingface.co/tencent/WeMM-Embedding-Omni-0.9B),
[FP8](https://huggingface.co/tencent/WeMM-Embedding-Omni-0.9B-FP8),
[GGUF](https://huggingface.co/tencent/WeMM-Embedding-Omni-0.9B-GGUF).
Quantização pode mudar os vetores. Benchmarks BF16 do fornecedor não certificam
FP8/GGUF nem performance/paridade no iPhone.

Compare os mesmos arquivos com o servidor GGUF de referência:

```sh
python tools/compare_wemm.py --worker http://IP_DO_IPHONE:8085 \
  --reference http://127.0.0.1:8091 --output build/wemm-device-parity.json \
  foto.jpg orientada.jpg desenho.png
```

O relatório contém hashes e métricas, sem vetores/imagens. O limite padrão de
cosseno é 0,999. `--native-library` permite testar a ponte C++ no host antes do
build Apple; esse teste não substitui a medição com ImageIO e o runtime no iPhone.

Medição de preparação em 12/12/2026, com astronaut/chelsea/coffee e JPEG com EXIF:
a ponte C++ CPU reproduziu exatamente os quatro vetores do servidor GGUF CPU
(erro absoluto máximo zero). Comparando os pipelines completos com os checkpoints
HF oficiais na RTX 5070, o cosseno contra GGUF foi 0,974369–0,986646 para BF16 e
0,975749–0,985926 para FP8; FP8 contra BF16 ficou em 0,998690–0,999261.
Transformers 5.11.0, PyTorch 2.15.0+cu132, SDPA, vetores completos 1024d.
Os pesos HF foram conferidos por SHA-256 contra a revisão/LFS oficial. Essas
comparações incluem diferenças de runtime e processamento visual: não isolam
o efeito da quantização e não medem qualidade de recuperação. Não misturar
identidades nos índices. Relatórios locais: `build/wemm-host-independent.json` e
`build/wemm-pipeline-comparison.json`; nenhum deles certifica o iPhone.
`tools/compare_hf_gguf.py` permite repetir a comparação dos checkpoints locais.

Medição no iPhone 17, app **0.6.0 (22)**, CPU com quatro threads e os mesmos
pesos/perfil: os três PNG tiveram cossenos **0,999696–0,999932** contra o
servidor GGUF CPU. A primeira carga levou **13,86 s**; as inferências levaram
**1,74–3,40 s**, conforme imagem, com reutilização do modelo e sem nova carga
de pesos nas chamadas seguintes. Esses tempos são das amostras, não um benchmark
de carga sustentada.

O JPEG com EXIF ficou em **0,998088**, abaixo do limite 0,999. Remover somente
o EXIF, preservando os dados JPEG comprimidos, produziu o mesmo resultado.
Decodificar esse JPEG com Pillow e enviar RGB em PNG elevou o cosseno para
**0,999910**. A diferença aponta para o decode JPEG ImageIO/Pillow; não foi
atribuída a uma transposição EXIF. Para comparar índices que usam Pillow,
padronizar a decodificação no cliente e transportar PNG evita essa diferença
observada, sem garantir outros formatos ou imagens. O status continua
`gguf_device_unverified`: quatro amostras não certificam paridade de produção.
As medições ficam em `tools/models/wemm/comparison-device.json`, sem pixels
ou vetores.

O cancelamento cooperativo também foi exercitado durante a inferência no
iPhone: estado terminal `cancelled`, HTTP 409, sem vetor devolvido. A chamada
seguinte concluiu com vetor 1024d de norma L2 ~1, após recarregar o modelo
liberado pelo cancelamento. Outros clientes LAN estavam enviando thumbnails;
os contadores globais não foram usados como evidência isolada desse teste.
