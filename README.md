# ios-vision-worker

Na Fase 2, o app SwiftUI recebe imagens pela LAN, lê metadados via ImageIO e
pode validá-los com uma regra WebAssembly local. O worker mantém uma FIFO serial,
aplica limites térmicos e de memória e estima durações por perfil de entrada.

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
    Runtime/                      ABI Wasm de pipeline e renderização OLED
    Models/                       contrato de cache de 1 slot; vazio nesta fase
    UI/                           OLEDStatusView
  Tests/                          conservação, FIFO, ImageIO, EMA, orçamento e UI Wasm
  Examples/                       exemplo Rust sem WASI para ui.wasm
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
XcodeGen instalados, use Xcode 16+ (Swift 6) com acesso ao GitHub para resolver WasmKit 0.2.2 e suas dependências SwiftPM:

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
versão do app, IPv4 local, porta, estado, temperatura, memória disponível, contadores e o estado do job ativo (ou “nenhum”). O botão discreto “Cancelar job” sinaliza o cancelamento cooperativo. O app
mantém o brilho configurado no iOS ao abrir ou voltar ao primeiro plano
(`isSleepMode = false`). O botão **Sleep**, sempre disponível tanto no layout
nativo quanto no `ui.wasm`, salva o brilho atual, aplica o teto de **12%**
(sem aumentar um brilho que já esteja abaixo dele) e ativa o deslocamento
suave de pixels a cada **30 segundos**. **Acordar** restaura o brilho salvo e
desativa o deslocamento. O Sleep só altera a apresentação; o worker continua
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
`queue_depth`, `active_model`, `completed_jobs`, `failed_jobs`, `estimated_ms`, `confidence` e `jobs`. O array `jobs` contém somente o job ativo e os aguardando, com `job_id`, `state`, `queue_wait_ms` e `queue_order` (`0` é o ativo).
Os contadores incluem apenas jobs admitidos que terminam em `completed` ou
`failed`. Recusas antes da admissão (por exemplo, fila cheia ou orçamento
excedido) e jobs `cancelled` não contam como falha/conclusão. Uma falha depois
da admissão, inclusive revalidação do orçamento ao sair da fila, conta como
falha; somente jobs concluídos sem erro entram na EMA.
`active_model` é sempre `null` nesta fase; a estimativa começa em `null` e usa EMA
(alpha 0,2) do perfil do último job concluído nesta sessão. A memória é reportada em MiB, apesar do nome
do campo exigido `available_memory_mb`; não representa RAM física total.

`POST /pipelines/run` recebe **bytes crus de uma imagem**, sem multipart ou JSON,
com `Content-Type: image/*` ou `application/octet-stream` e `Content-Length`.
Responde HTTP 200 após concluir o job, com `job_id`, `image` (`width`, `height`,
`format` como UTI, `frame_count`), `metrics` (`input_bytes`, `queue_wait_ms`,
`metadata_ms`, `decode_ms`, `load_ms`, `infer_ms`, `execution_ms`, `total_ms`),
`estimated_ms`, `confidence` e `wasm`. O relógio monotônico mede a leitura
ImageIO em `decode_ms` (metadados, sem materializar o bitmap). Carga de modelo
e inferência consomem zero nesta fase. O tempo total inclui fila e execução.

### Estimar e aplicar um orçamento

Consulte o perfil da imagem antes do upload informando o tamanho em bytes:

```bash
curl --json '{"input_bytes":524288}' http://192.168.1.50:8085/pipelines/estimate
curl --fail-with-body -H 'Content-Type: image/jpeg' -H 'X-Max-Budget-MS: 250' \
  --data-binary @foto.jpg http://192.168.1.50:8085/pipelines/run
```

A consulta retorna `estimated_ms`, `samples`, `confidence` e, após a primeira
amostra, `stages` com a EMA de cada duração. A chave usa o pipeline `metadata`,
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

### Consultar e cancelar jobs

`POST /pipelines/run` retorna o UUID do job em `job_id`. Para poder consultar
ou cancelar enquanto o POST estiver aberto, gere um UUID e envie-o em
`X-Job-ID`. O servidor rejeita com 409 um ID já em uso ou presente no histórico.

`GET /pipelines/jobs` lista no máximo três jobs ativos/enfileirados com `job_id`, `state`, `queue_wait_ms` e `queue_order`. `GET /pipelines/jobs/{id}` retorna `job_id` e `state` com HTTP 200 (202 durante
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
imports de host. Sem regra de validação, um teste que termina a espera retorna
`wasm.status: "waited"`. A espera entra no orçamento como tempo adicional e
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

O app procura `Documents/ui.wasm`, visível em **Arquivos → No Meu iPhone →
Vision Worker**. Substitua o arquivo para alterar o conteúdo sem recompilar o IPA;
a tela atualiza em até dois segundos. Remova-o para voltar à tela SwiftUI nativa.
Módulo ausente, trap, arquivo acima de 256 KiB, memória acima de 4 MiB, saída
acima de 8 KiB, JSON inválido ou layout fora dos limites também usa o fallback.
O Wasm não controla brilho, Sleep, bloqueio automático, deslocamento de pixels,
fila ou ação de cancelamento. O botão nativo **Sleep / Acordar** permanece
acessível mesmo com módulos antigos ou com o fallback ativo.

Os botões **Resumo**, **Fila**, **Acessos** e **Rede** navegam pelos dados sem
reduzir o texto a uma única tela. Resumo mostra versão/build, endpoint, estado,
memória, térmico, contadores, EMA/confiança e AWAKE/SLEEP. Fila mostra todos os
jobs ativos/aguardando, posição, estado e espera real (congelada ao iniciar o
job). Acessos permite percorrer os oito registros recentes em duas páginas de
quatro, incluindo bytes, dimensões, estado/resultado, duração e módulos/estado
Wasm. Rede mostra IPv4, porta, listener, mensagem do servidor e origem da
configuração de IP/porta. O conteúdo pode rolar; Sleep e cancelamento ficam fora
da rolagem. Os mesmos dados estão disponíveis no fallback nativo.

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
`server_message`, `ui_page` (`overview`, `queue`, `accesses`, `network`),
`access_page` (0 ou 1) e até oito `recent_accesses`. Os campos são aditivos:
módulos antigos podem ignorá-los, sem mudar a ABI nem o schema de saída.
O exemplo Rust mostra `SYSTEM / AWAKE` ou `SYSTEM / SLEEP`; com hosts
antigos sem esse campo, preserva `SYSTEM / LIVE`. Cada acesso contém bytes, dimensões
quando disponíveis, estado/resultado, duração e módulos (`validate.wasm`,
`wait.wasm` ou `fallback`). `/health` inclui até 64 desses resumos; a UI recebe
os oito mais recentes. São metadados; bytes das imagens não são retidos.

A saída aceita `title`, `subtitle`, `sections` (até quatro; cada seção tem
`title` e `rows`) ou `rows` simples, com máximo total de oito linhas, e
`show_cancel_button`. Cada linha exige `label`, `value` e `tone`: `normal`,
`accent`, `warning` ou `muted`; textos têm limite de 80 caracteres. O SwiftUI só
mostra o botão pedido pelo módulo quando existe job ativo e executa o
cancelamento no worker nativo.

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

Copie `ui.wasm` para **Arquivos → No Meu iPhone → Vision Worker**. O exemplo
usa allocator próprio, não importa WASI, e usa os campos de estado recebidos.
O teto de brilho em 12% e o pixel shift de 30 segundos são ativados manualmente
pelo **Sleep**; Sleep e idle timer permanecem sob controle do app.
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
reconhecida e `431` cabeçalhos acima de 16 KiB. O servidor suporta `100-continue`,
fecha a conexão após cada resposta e rejeita chunked/pipelining. Limita conexões
admitidas a 12, upload a 15 s e espera de resposta a 60 s. Desconexão ou timeout
cancela o job associado: jobs na fila são removidos, e jobs ativos recebem
cancelamento cooperativo. O slot FIFO só avança quando o pipeline ativo termina.
Cancelamentos não afetam contadores concluídos/falhos nem a EMA. Não há retry
automático nem idempotência nesta fase. Use apenas em LAN confiável: não há
autenticação/TLS neste esqueleto e o listener não deve ser exposto à internet.
