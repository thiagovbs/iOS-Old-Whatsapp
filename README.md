# Teste de execução nativa no iPod

Este protótipo valida a compilação, a instalação e a abertura de um app próprio no iPod touch 6 com iOS 12.5.8. A tela mostra **App iniciado** e a versão do sistema. É o primeiro teste antes de integrar o motor de mensagens.

## Compilar no Mac

Com o Xcode instalado e selecionado como ferramenta de desenvolvimento, execute na raiz do projeto:

```bash
bash build-ipa.sh
```

O script compila o app para ARM64 com alvo iOS 12.0 e gera `build/IPodProbe.ipa`. Ele confere a assinatura ad hoc local, a arquitetura, a versão mínima no Mach-O e a integridade do IPA. O fluxo se destina ao iPod de teste com jailbreak e AppSync Unified.

## Validar no iPod

Transfira o IPA para a pasta Documentos do iPod. Instale pelo Filza e abra **Teste iPod**. O resultado esperado é **App iniciado / iOS 12.5.8**. Se o app não abrir, procure um relatório referente a `IPodProbe` em `/var/mobile/Library/Logs/CrashReporter`.

## Prova de conceito do QR

O build sem argumentos funciona sem rede. A variante de QR usa o Go 1.26 ou posterior e inclui o motor no executável.

```bash
bash build-ipa.sh --qr
```

O arquivo gerado é `build/IPodProbe-QR.ipa`. Abra **Teste QR** ao lado de **Teste iPod**. O app solicita um QR diretamente do iPod e encerra a conexão antes de a imagem aparecer. O resultado esperado é **QR recebido / Sessão de teste encerrada**. A imagem serve apenas como evidência do teste e não permite vincular uma conta. O teste não persiste dados de sessão.

O build QR fornece uma implementação local de `SecTrustCopyCertificateChain` para o iOS 12. Ela só lê a cadeia que o sistema já avaliou. O build falha se o executável continuar importando esse símbolo do sistema.
