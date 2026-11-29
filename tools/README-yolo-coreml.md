# YOLO11: exportação e gate de detecção

`convert_yolo_coreml.py` é independente do conversor de embeddings. Não cria
`manifest.json` de embeddings. O worker lê metadata.json/labels.json dos roles YOLO
instalados em Documents/models; a integração e os exemplos HTTP estão no README principal.

Use Python Core ML 3.11 com `requirements-coreml.txt`. A exportação roda em outro
processo Python com Ultralytics 8.3.243 / Torch 2.9.1, ONNX 1.18.0 (wheel Python 3.13) e onnxslim
0.1.82, ml-dtypes 0.5.4 e ONNX Runtime 1.23.2. O ambiente Core ML mantém ONNX 1.17.0 / ORT 1.20.1. Esses pacotes podem ser fornecidos por `--export-pythonpath` (overlay
compatível com a versão do Python de exportação). Desative atualização automática
com `YOLO_AUTOINSTALL=false`; o script já faz isso no subprocesso. As versões
realmente utilizadas ficam nos relatórios.

Crie uma configuração **local**, por exemplo `build/yolo/config.json`:

```json
{
  "yolo11n": {
    "checkpoint": "/path/to/yolo11n.pt",
    "images": ["/data/coco/a.jpg", "/data/coco/b.jpg", "/data/alpr/c.jpg"]
  },
  "vehicle_full": {
    "checkpoint": "/path/to/vehicle_full/weights/best.pt",
    "images": ["/data/alpr/a.jpg", "/data/alpr/b.jpg", "/data/coco/c.jpg"]
  },
  "plate_full3": {
    "checkpoint": "/path/to/plate_full3/weights/best.pt",
    "images": ["/data/alpr/plate-a.jpg", "/data/alpr/plate-b.jpg", "/data/coco/c.jpg"]
  }
}
```

```sh
.venv-coreml/bin/python tools/convert_yolo_coreml.py \
  --config build/yolo/config.json \
  --export-python /path/to/ultralytics-env/bin/python \
  --export-pythonpath build/yolo-export-deps
.venv-coreml/bin/python -m unittest discover -s tools -p 'test*coreml*.py'
```

Cada role gera `model.onnx`, `model.mlpackage`, `metadata.json`, `labels.json`,
`export.json`, `fixtures.npz` e `parity_report.json` em `build/coreml-models/`.
`fixtures.npz` contém os tensores de entrada e referência para repetição no Mac;
trate-os como imagens privadas do dataset. Os relatórios registram nomes e hashes,
sem caminhos pessoais. O checkpoint é copiado para build antes da exportação;
a origem permanece intacta. A configuração não deve entrar no controle de versão.

A entrada é `image_tensor`, float32 NCHW `[1,3,640,640]`, RGB `[0,1]`.
A saída é `detections`, float32 `[1,4+classes,8400]`: `cx,cy,w,h` em pixels
no espaço letterbox, scores por classe, sem objectness e sem NMS. Pesos e
intermediários do ML Program são convertidos com precisão FLOAT16, target iOS18.
O tensor é preparado com EXIF transpose, RGB, LetterBox centralizado com padding
114 / OpenCV INTER_LINEAR e divisão por 255. Nenhum preprocessamento está
embutido no pacote tensorial; o host deve implementar esse contrato.

A referência é o checkpoint PyTorch FP32 independente (recarregado sem flags de
exportação). O gate compara ONNX Runtime FP32, onnx2torch FP32, TorchScript FP32
e onnx2torch FP16 contra a referência usando o **mesmo tensor**. Faz argmax de
classe por anchor, conf >0.25, NMS por classe com IoU >0.45 e max_det=300.
Matching bipartido exige classe idêntica, IoU >=0.98 e delta de score <=0.02.
Detecções extras ou ausentes falham; imagens vazias são registradas, mas um
conjunto inteiro sem detecções não passa. A média/mínimo de IoU inclui pares aprovados e, separadamente identificados,
pares residuais da mesma classe com IoU positivo (matching guloso para diagnóstico).
Esses pares reprovados nunca aprovam o gate. missing/extra contam os não pareados
pelo gate; unpaired_reference/actual excluem também os pares de diagnóstico.
Consulte as detecções completas para diagnosticar classes divergentes. A saída do processo é não zero em falha.

Sucesso no Linux é `simulation_passed_coreml_pending`, com
`coreml_verified=false`. A simulação PyTorch half **não executa** o programa MIL,
nem reproduz necessariamente casts seletivos/fusões/backend Core ML. O pacote é
reaberto com `MLModel(skip_model_load=True)` e sua assinatura é validada. SHA-256
registra checkpoint, ONNX, fixtures e cada arquivo do pacote; o digest do pacote
usa o mapa ordenado de caminhos relativos e hashes com JSON compacto.

Para certificação final: executar `MLModel.predict` no macOS com os mesmos
fixtures e o mesmo gate; depois medir decode ImageIO, EXIF, letterbox, NMS e
resultados no iPhone em CPU/GPU/ANE. Usar imagens representativas adicionais,
incluindo cenas com várias classes, objetos pequenos, oclusões e casos perto dos
limiares. Estes testes medem paridade entre backends, não acurácia contra labels.
O conjunto pequeno de smoke test não certifica as 80 classes COCO.

Referências: [Ultralytics ONNX export](https://docs.ultralytics.com/integrations/onnx/)
e [Apple ML Program](https://apple.github.io/coremltools/docs-guides/source/convert-to-ml-program.html).
