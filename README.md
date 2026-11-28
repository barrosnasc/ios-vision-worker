# ios-vision-worker

O app SwiftUI recebe imagens pela LAN, lê metadados via ImageIO e
analisa-os com um módulo WebAssembly real (`analyze.wasm`), podendo também
validá-los com uma regra local (`validate.wasm`). O worker mantém uma FIFO serial,
aplica limites térmicos e de memória e estima durações por perfil de entrada.
A versão 0.3.0 (12) acrescenta inferência Core ML sob demanda para SigLIP, DINO,
CCIP e Danbooru; os pesos são instalados separadamente em Documents/models/.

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
    Models/                       runner Core ML e cache de 1 slot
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
2. O runner `macos-15` instala XcodeGen via Homebrew com cache dos downloads,
   compila/testa os exemplos Rust, inclui `analyze.wasm` no bundle, valida
   Swift/plist, gera o projeto, executa testes em um simulador iPhone e
   compila `VisionWorker` em Release para `generic/platform=iOS` sem assinatura.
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
`active_model` identifica o modelo realmente carregado no slot Core ML (ou `null`); a estimativa começa em `null` e usa EMA
(alpha 0,2) do perfil do último job concluído nesta sessão. A memória é reportada em MiB, apesar do nome
do campo exigido `available_memory_mb`; não representa RAM física total.

`POST /pipelines/run` recebe **bytes crus de uma imagem**, sem multipart ou JSON,
com `Content-Type: image/*` ou `application/octet-stream` e `Content-Length`.
Responde HTTP 200 após concluir o job, com `job_id`, `image` (`width`, `height`,
`format` como UTI, `frame_count`, `orientation`, `input_bytes`, `has_alpha`, `bit_depth`), `request`, `metrics` (`input_bytes`, `queue_wait_ms`,
`metadata_ms`, `decode_ms`, `load_ms`, `infer_ms`, `execution_ms`, `total_ms`),
`estimated_ms`, `confidence` e `wasm`. O relógio monotônico mede a leitura
ImageIO em `metadata_ms`; `decode_ms` inclui metadados e o pré-processamento
quando há inferência. `load_ms` e `infer_ms` medem trabalho Core ML real; no
modo de metadados são zero. O tempo total inclui fila e execução.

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

O IPA 0.3.0 (10) inclui o **HUD 2** em `bundle/ui.wasm`. Uma cópia em
`Documents/ui.wasm` continua tendo prioridade; substitua a cópia antiga pelo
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
preservada. Sleep/Acordar/cancelamento ficam fora da rolagem e do pixel shift;
apenas o conteúdo informativo se desloca. Sleep/brilho/idle timer continuam no
host. O renderer aceita oito linhas/quatro seções e entrada de 16 KiB. Se o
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

`models` e `steps` são parâmetros de query separados por vírgula, enquanto o corpo
continua sendo a imagem crua. Aceita aliases `tagger`/`danbooru` (tags + rating)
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
modelo em cache. O runner usa um único slot, libera o anterior antes da troca,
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
```

Pacotes, fixtures, ONNX, relatórios locais e pesos não entram no Git nem no IPA
principal. O build sem modelos continua utilizável para metadados/Wasm.
