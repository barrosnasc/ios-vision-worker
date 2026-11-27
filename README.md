# ios-vision-worker

Fase 1: app SwiftUI para iPhone, servidor HTTP na LAN, FIFO serial limitada,
conservação térmica/de memória e tela ativa com proteção OLED. O pipeline lê
**metadados reais** com ImageIO; Wasm e cache de modelos têm contratos/stubs,
sem runtime WebAssembly ou modelos de ML instalados.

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
    Pipeline/                     ImageIO fora da main thread
    Runtime/                      interface Wasm e implementação stub
    Models/                       contrato de cache de 1 slot; vazio nesta fase
    UI/                           OLEDStatusView
  Tests/                          conservação, parser, FIFO e ImageIO
scripts/validate.py               validação de sintaxe/configuração no Linux/macOS
.github/workflows/build-ios-ipa.yml
```

## Gerar o IPA pelo GitHub Actions

1. Publique estes arquivos em um repositório GitHub, na branch `main`, com Actions
   habilitado. Um push para `main` inicia o workflow; também é possível usar
   **Actions → Build unsigned iOS IPA → Run workflow**.
2. O runner `macos-15` instala XcodeGen via Homebrew com cache dos downloads,
   valida Swift/plist, gera o projeto, executa testes em um simulador iPhone e
   compila `VisionWorker` em Release para `generic/platform=iOS` sem assinatura.
3. Baixe o artefato **VisionWorker-unsigned** da execução concluída. Extraia o ZIP
   do artefato: dentro dele estará **VisionWorker-unsigned.ipa**, cujo conteúdo é
   `Payload/VisionWorker.app`. O IPA não é instalável diretamente sem assinatura.

Nenhum certificado, provisioning profile, secret ou entitlement especial é
necessário. O workflow não publica releases nem envia o app à App Store.

## Geração reprodutível e validação local

O `.xcodeproj` é gerado e ignorado pelo controle de versão. No macOS, com Xcode e
XcodeGen instalados:

```bash
brew install xcodegen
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

Para validar todos os Swift, os dois YAML, o plist e a sintaxe bash do workflow:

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

## Usar e testar na LAN

Deixe o app aberto em primeiro plano, na mesma LAN do computador. A tela mostra
IPv4 local, porta, estado, temperatura, memória disponível e contadores. O app
reduz o brilho a no máximo 12%, desativa o bloqueio automático enquanto o HTTP
estiver pronto e desloca o conteúdo suavemente a cada 30 segundos. Ao ir ao
background, encerra o listener e restaura o brilho/bloqueio automático. O iOS
pode suspender o processo; não há suporte a worker permanente em background.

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
`queue_depth`, `active_model`, `completed_jobs`, `failed_jobs` e `estimated_ms`.
`active_model` é sempre `null` nesta fase; a estimativa começa em `null` e usa EMA
(alpha 0,2) das execuções concluídas. A memória é reportada em MiB, apesar do nome
do campo exigido `available_memory_mb`; não representa RAM física total.

`POST /pipelines/run` recebe **bytes crus de uma imagem**, sem multipart ou JSON,
com `Content-Type: image/*` ou `application/octet-stream` e `Content-Length`.
Responde HTTP 200 após concluir o job, com `job_id`, `image` (`width`, `height`,
`format` como UTI, `frame_count`), `metrics` (`input_bytes`, `queue_wait_ms`,
`metadata_ms`, `execution_ms`, `total_ms`), `estimated_ms` e
`wasm: {"engine":"stub","status":"not_implemented"}`. As durações são medidas
com relógio monotônico; somente metadados são lidos, sem decodificação completa,
validação de todos os pixels ou inferência. Jobs são voláteis, sem persistência.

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
reconhecida e `431` cabeçalhos acima de 16 KiB. O servidor suporta `100-continue`,
fecha a conexão após cada resposta e rejeita chunked/pipelining. Limita conexões
admitidas a 12, upload a 15 s e espera de resposta a 60 s. Jobs já admitidos podem
terminar mesmo se o cliente desconectar ou atingir o timeout; não há retry
automático nem idempotência nesta fase. Use apenas em LAN confiável: não há
autenticação/TLS neste esqueleto e o listener não deve ser exposto à internet.
