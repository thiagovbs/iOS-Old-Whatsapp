<p align="center">
  <img src="RetroZap-icon.png" width="112" alt="Ícone do RetroZap">
</p>

<h1 align="center">RetroZap</h1>

<p align="center">Um cliente independente para conversar pelo WhatsApp em um iPod touch com iOS 12.</p>

O RetroZap dá uma nova função a um iPod que já ficou para trás nas atualizações. O app roda no próprio aparelho, conecta pelo Wi‑Fi e usa o teclado nativo do iOS. O computador só entra para compilar uma versão do app.

## O que você pode fazer

- **Conversar pelo iPod.** Abra uma conversa individual ou um grupo, envie texto e receba respostas da sua conta vinculada. Nas conversas em grupo, cada mensagem identifica quem a enviou.
- **Retomar conversas existentes.** O RetroZap importa o histórico que o celular disponibilizar e guarda uma cópia local por conta. Dentro de uma conversa, **Mais antigas** mostra o que já está salvo ou pede mais mensagens ao celular.
- **Trocar mídia e localização.** Envie imagens, figurinhas WebP estáticas, documentos, arquivos de áudio, vídeos MP4 e GIFs. Envie uma localização por coordenadas ou abra um ponto recebido no Mapas. Em **Detalhes**, a galeria reúne mídia, links e documentos da conversa.
- **Alternar entre contas.** O menu flutuante leva a **Conversas**, **Nova** e **Contas**. Cada conta tem sua própria sessão e histórico, e as outras contas continuam conectadas enquanto o app está aberto.
- **Acompanhar novas mensagens.** Avisos dentro do RetroZap levam à conversa certa, inclusive quando a mensagem chega em outra conta. Os contadores mostram o que ainda está por ler.
- **Encontrar uma mensagem.** Busque pelo texto na lista de conversas ou dentro de uma conversa. Toque no resultado para abrir a mensagem no contexto em que ela chegou.
- **Agir sobre uma mensagem.** Mantenha pressionado para responder com citação, reagir, encaminhar, editar ou apagar mensagens próprias. Favoritos e mensagens fixadas ficam no histórico local e aparecem em **Detalhes**.
- **Acompanhar a entrega.** Veja o estado ao lado do horário da mensagem. Nos grupos, o indicador parcial sinaliza confirmação de um participante. A conversa mostra quando alguém está digitando.
- **Organizar conversas.** Arquive, silencie, fixe e marque como não lida pelo menu da conversa. Filtre por não lidas, grupos ou conversas individuais. Use **Selecionar** para arquivar, desarquivar ou excluir várias no iPod.
- **Gerenciar a privacidade.** Proteja a abertura de conversas locais com o código do iPod e gerencie os contatos bloqueados da conta em **Contas**. Defina quando novos textos devem desaparecer em **Detalhes**. Textos com prazo válido somem do histórico ao vencer. O seletor de anexos também oferece envio de imagem de visualização única, que é aberta pelo destinatário no WhatsApp.

## Para qual aparelho?

O projeto foi criado para o **iPod touch de 6ª geração com iOS 12.5.8 e jailbreak**. A vinculação e a troca de mensagens individuais de texto já funcionaram nesse aparelho. Os recursos da versão 0.7 ainda precisam de validação no iPod. O histórico disponível depende do celular e da conta.

RetroZap é um projeto independente e não tem vínculo com WhatsApp ou Meta.

<details>
<summary>Compilar e instalar</summary>

### RetroZap para o iPod

No Mac, com Xcode e Go 1.26 ou posterior:

```bash
bash build-ipa.sh --link
```

O arquivo gerado é `build/IPodProbe-Link.ipa`. No iPod com AppSync Unified, abra o IPA pelo Filza. Em uma atualização, instale por cima da versão anterior para preservar a sessão. Para adicionar uma conta, abra **Contas → Adicionar conta** e escaneie o QR em **Aparelhos conectados** no celular.

O histórico fica na área privada do app e é excluído do backup. Atualizar o app não força um novo lote de histórico para contas já vinculadas. Para solicitar mensagens anteriores de uma conversa, o celular precisa reconhecer uma mensagem já conhecida no iPod.

O limite de anexos é 20 MB. O envio de figurinhas aceita WebP estático de 512 × 512 e até 100 KB. Algumas prévias antigas ou animadas podem estar disponíveis apenas como arquivo. Anexos cujo download expirou no WhatsApp podem não abrir.

### Builds de diagnóstico

`bash build-ipa.sh` gera `build/IPodProbe.ipa`, que confirma a abertura de um app nativo. `bash build-ipa.sh --qr` gera `build/IPodProbe-QR.ipa`, que recebe um QR e encerra a sessão sem vincular a conta.

Os builds usam ARM64 com alvo iOS 12.0 e assinatura ad hoc local. As variantes com Go incluem ajustes de compatibilidade com o Security.framework e com o runtime ARM64 do iOS 12.

</details>
