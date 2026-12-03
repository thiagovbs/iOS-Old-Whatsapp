//go:build ipod_link

package main

import "C"

import (
	"bytes"
	"context"
	"image"
	_ "image/jpeg"
	"image/png"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"golang.org/x/image/webp"
	"google.golang.org/protobuf/proto"
)

const maxAttachmentBytes = 20 * 1024 * 1024

type downloadable interface {
	whatsmeow.DownloadableMessage
	GetFileLength() uint64
}

func downloadInfo(message *waE2E.Message) (downloadable, string, string) {
	if sticker := message.GetStickerMessage(); sticker != nil {
		return sticker, "sticker", "figurinha.webp"
	}
	if picture := message.GetImageMessage(); picture != nil {
		extension := ".jpg"
		if picture.GetMimetype() == "image/png" {
			extension = ".png"
		}
		return picture, "image", "imagem" + extension
	}
	if document := message.GetDocumentMessage(); document != nil {
		return document, "document", safeAttachmentName(document.GetFileName())
	}
	return nil, "", ""
}

func safeAttachmentName(name string) string {
	name = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, filepath.Base(strings.ReplaceAll(name, "\\", "/")))
	if name == "" || name == "." || name == ".." || name == "/" || len(name) > 180 {
		return "documento"
	}
	return name
}

func describeAttachment(result *chatMessage, message *waE2E.Message) bool {
	_, kind, name := downloadInfo(message)
	if kind == "" {
		return false
	}
	media := &waE2E.Message{
		StickerMessage:  message.GetStickerMessage(),
		ImageMessage:    message.GetImageMessage(),
		DocumentMessage: message.GetDocumentMessage(),
	}
	data, err := proto.Marshal(media)
	if err != nil {
		return false
	}
	result.Kind, result.Filename, result.Media = kind, name, data
	switch kind {
	case "image":
		result.Text = strings.TrimSpace(message.GetImageMessage().GetCaption())
		if result.Text == "" {
			result.Text = "Imagem"
		}
	case "sticker":
		result.Text = "Figurinha"
	default:
		result.Text = name
	}
	return true
}

//export SendLinkAttachment
func SendLinkAttachment(path, recipient, file, kindName *C.char) *C.char {
	jid, err := types.ParseJID(C.GoString(recipient))
	if err != nil || !isSupportedChat(jid) || jid.Device != 0 {
		return C.CString("Destinatário inválido.")
	}
	_, _, account := historyAccount(C.GoString(path))
	if account == nil {
		return C.CString("Conecte a conta antes de enviar arquivos.")
	}
	account.Lock()
	client, ctx := account.client, account.context
	account.Unlock()
	if client == nil || !client.IsLoggedIn() {
		return C.CString("Conecte a conta antes de enviar arquivos.")
	}
	filename := C.GoString(file)
	info, err := os.Stat(filename)
	if err != nil || !info.Mode().IsRegular() || info.Size() < 1 || info.Size() > maxAttachmentBytes {
		return C.CString("Escolha um arquivo de até 20 MB.")
	}
	data, err := os.ReadFile(filename)
	if err != nil || len(data) == 0 || len(data) > maxAttachmentBytes {
		return C.CString("Não foi possível ler o arquivo.")
	}
	var config image.Config
	kind := C.GoString(kindName)
	mediaType := whatsmeow.MediaDocument
	mimeType := http.DetectContentType(data)
	switch kind {
	case "image":
		config, _, err = image.DecodeConfig(bytes.NewReader(data))
		if err != nil || (mimeType != "image/jpeg" && mimeType != "image/png") {
			return C.CString("Escolha uma imagem JPG ou PNG.")
		}
		mediaType = whatsmeow.MediaImage
	case "sticker":
		config, err = webp.DecodeConfig(bytes.NewReader(data))
		if err != nil || config.Width != 512 || config.Height != 512 || len(data) > 100*1024 {
			return C.CString("Escolha uma figurinha WebP de 512 × 512, até 100 KB.")
		}
		if _, err := webp.Decode(bytes.NewReader(data)); err != nil {
			return C.CString("Escolha uma figurinha WebP estática.")
		}
		mediaType, mimeType = whatsmeow.MediaImage, "image/webp"
	case "document":
		if detected := mime.TypeByExtension(filepath.Ext(filename)); detected != "" {
			mimeType = detected
		}
	default:
		return C.CString("Tipo de anexo inválido.")
	}

	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	upload, err := client.Upload(ctx, data, mediaType)
	if err != nil {
		return C.CString("Não foi possível carregar o anexo para envio.")
	}
	message := &waE2E.Message{}
	switch kind {
	case "image":
		message.ImageMessage = &waE2E.ImageMessage{
			URL: proto.String(upload.URL), DirectPath: proto.String(upload.DirectPath), Mimetype: proto.String(mimeType),
			FileLength: proto.Uint64(upload.FileLength), FileSHA256: upload.FileSHA256, FileEncSHA256: upload.FileEncSHA256,
			MediaKey: upload.MediaKey, Width: proto.Uint32(uint32(config.Width)), Height: proto.Uint32(uint32(config.Height)),
		}
	case "sticker":
		message.StickerMessage = &waE2E.StickerMessage{
			URL: proto.String(upload.URL), DirectPath: proto.String(upload.DirectPath), Mimetype: proto.String(mimeType),
			FileLength: proto.Uint64(upload.FileLength), FileSHA256: upload.FileSHA256, FileEncSHA256: upload.FileEncSHA256,
			MediaKey: upload.MediaKey, Width: proto.Uint32(512), Height: proto.Uint32(512), IsAnimated: proto.Bool(false),
		}
	case "document":
		name := safeAttachmentName(filename)
		message.DocumentMessage = &waE2E.DocumentMessage{
			URL: proto.String(upload.URL), DirectPath: proto.String(upload.DirectPath), Mimetype: proto.String(mimeType),
			FileLength: proto.Uint64(upload.FileLength), FileSHA256: upload.FileSHA256, FileEncSHA256: upload.FileEncSHA256,
			MediaKey: upload.MediaKey, FileName: proto.String(name), Title: proto.String(name),
		}
	}
	response, err := client.SendMessage(ctx, jid, message)
	if err != nil {
		return C.CString("Envio não confirmado. Confira no celular antes de tentar novamente.")
	}
	remote := response.Chat
	if !isSupportedChat(remote) {
		remote = jid
	}
	chat := canonicalChat(ctx, client, jid)
	record := chatMessage{ID: response.ID, Remote: remote.ToNonAD().String(), Chat: chat.String(),
		Peer: chatLabel(chat, ""), Time: response.Timestamp.Unix(), Outgoing: true}
	if describeAttachment(&record, message) {
		account.saveMessages(client, nil, []chatMessage{record})
	}
	return nil
}

//export DownloadLinkAttachment
func DownloadLinkAttachment(path, chat, id, cache *C.char, result **C.char) *C.char {
	*result = nil
	store, owner, account := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return C.CString("O histórico da conta não está disponível.")
	}
	account.Lock()
	client, ctx := account.client, account.context
	sameOwner := account.owner == owner
	account.Unlock()
	if !sameOwner || client == nil || !client.IsLoggedIn() {
		return C.CString("Conecte a conta antes de abrir anexos.")
	}
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	var payload []byte
	err := store.db.QueryRowContext(ctx, "SELECT media FROM texts WHERE owner = ? AND chat = ? AND id = ?",
		owner, C.GoString(chat), C.GoString(id)).Scan(&payload)
	message := &waE2E.Message{}
	if err != nil || proto.Unmarshal(payload, message) != nil {
		return C.CString("A referência do anexo não está disponível.")
	}
	media, kind, name := downloadInfo(message)
	if media == nil || media.GetFileLength() == 0 || media.GetFileLength() > maxAttachmentBytes {
		return C.CString("Este anexo está indisponível ou ultrapassa 20 MB.")
	}
	data, err := client.Download(ctx, media)
	if err != nil || len(data) == 0 || len(data) > maxAttachmentBytes {
		return C.CString("O WhatsApp não entregou o anexo. Ele pode ter expirado.")
	}
	if kind == "sticker" {
		config, err := webp.DecodeConfig(bytes.NewReader(data))
		if err == nil && config.Width <= 1024 && config.Height <= 1024 {
			if frame, err := webp.Decode(bytes.NewReader(data)); err == nil {
				var pngData bytes.Buffer
				if png.Encode(&pngData, frame) == nil {
					name, data = "figurinha.png", pngData.Bytes()
				}
			}
		}
	}
	folder, err := os.MkdirTemp(C.GoString(cache), "retrozap-media-")
	if err != nil {
		return C.CString("Não foi possível criar a prévia no iPod.")
	}
	file := filepath.Join(folder, name)
	if err := os.WriteFile(file, data, 0600); err != nil {
		os.Remove(folder)
		return C.CString("Não foi possível salvar a prévia no iPod.")
	}
	*result = C.CString(file)
	return nil
}
