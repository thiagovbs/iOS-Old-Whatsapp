//go:build ipod_link

package main

import "C"

import (
	"bytes"
	"context"
	"fmt"
	"image"
	"image/jpeg"
	"image/png"
	"math"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"golang.org/x/image/draw"
	"golang.org/x/image/webp"
	"google.golang.org/protobuf/proto"
)

const maxAttachmentBytes = 20 * 1024 * 1024

func photoThumbnail(data []byte, width, height int) []byte {
	if width < 1 || height < 1 || int64(width)*int64(height) > 12_000_000 {
		return nil
	}
	original, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil
	}
	scale := min(1.0, 128.0/float64(max(width, height)))
	out := image.NewRGBA(image.Rect(0, 0, max(1, int(float64(width)*scale)), max(1, int(float64(height)*scale))))
	draw.ApproxBiLinear.Scale(out, out.Bounds(), original, original.Bounds(), draw.Src, nil)
	var encoded bytes.Buffer
	if err := jpeg.Encode(&encoded, out, &jpeg.Options{Quality: 56}); err != nil || encoded.Len() > 8192 {
		return nil
	}
	return encoded.Bytes()
}

type downloadable interface {
	whatsmeow.DownloadableMessage
	GetFileLength() uint64
}

func hasViewOnceAttachment(message *waE2E.Message) bool {
	return message.GetViewOnceMessage() != nil || message.GetViewOnceMessageV2() != nil ||
		message.GetViewOnceMessageV2Extension() != nil || message.GetImageMessage().GetViewOnce() ||
		message.GetAudioMessage().GetViewOnce() || message.GetVideoMessage().GetViewOnce()
}

func downloadInfo(message *waE2E.Message) (downloadable, string, string) {
	if hasViewOnceAttachment(message) {
		return nil, "", ""
	}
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
	if audio := message.GetAudioMessage(); audio != nil {
		kind := "audio"
		if audio.GetPTT() {
			kind = "voice"
		}
		return audio, kind, "audio" + audioExtension(audio.GetMimetype())
	}
	if video := message.GetVideoMessage(); video != nil {
		if video.GetGifPlayback() {
			return video, "gif", "animacao.mp4"
		}
		return video, "video", "video.mp4"
	}
	return nil, "", ""
}

func audioExtension(mimeType string) string {
	base, _, _ := mime.ParseMediaType(mimeType)
	switch base {
	case "audio/aac", "audio/aacp":
		return ".aac"
	case "audio/mp4", "audio/m4a", "audio/x-m4a":
		return ".m4a"
	case "audio/mpeg", "audio/mp3":
		return ".mp3"
	case "audio/ogg", "audio/opus", "application/ogg":
		return ".ogg"
	case "audio/wav", "audio/wave", "audio/x-wav":
		return ".wav"
	case "audio/amr":
		return ".amr"
	default:
		return ".audio"
	}
}

func outgoingAudioMIME(data []byte) string {
	// ADTS frames and MP3 frames start with a sync word. The MPEG layer
	// bits distinguish the formats when an MP3 has no ID3 tag.
	if len(data) >= 7 && data[0] == 0xff {
		switch {
		case data[1]&0xf6 == 0xf0:
			return "audio/aac"
		case data[1]&0xe0 == 0xe0 && data[1]&0x18 != 0x08 && data[1]&0x06 != 0 &&
			data[2]&0xf0 != 0xf0 && data[2]&0x0c != 0x0c:
			return "audio/mpeg"
		}
	}
	switch http.DetectContentType(data) {
	case "audio/mpeg":
		return "audio/mpeg"
	case "video/mp4":
		return "audio/mp4"
	case "application/ogg":
		if len(data) >= 28 {
			packetStart := 27 + int(data[26])
			if packetStart < len(data) && bytes.HasPrefix(data[packetStart:], []byte("OpusHead")) {
				return "audio/ogg; codecs=opus"
			}
		}
	}
	if len(data) >= 12 && string(data[4:12]) == "ftypM4A " {
		return "audio/mp4"
	}
	return ""
}

func validCoordinates(latitude, longitude float64) bool {
	return !math.IsNaN(latitude) && !math.IsNaN(longitude) &&
		math.Abs(latitude) <= 90 && math.Abs(longitude) <= 180
}

func parseLocation(value string) *waE2E.LocationMessage {
	lat, lon, ok := strings.Cut(value, ",")
	if !ok {
		return nil
	}
	latitude, latErr := strconv.ParseFloat(strings.TrimSpace(lat), 64)
	longitude, lonErr := strconv.ParseFloat(strings.TrimSpace(lon), 64)
	if latErr != nil || lonErr != nil || !validCoordinates(latitude, longitude) {
		return nil
	}
	return &waE2E.LocationMessage{DegreesLatitude: proto.Float64(latitude), DegreesLongitude: proto.Float64(longitude)}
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
	if location := message.GetLocationMessage(); location != nil {
		latitude, longitude := location.GetDegreesLatitude(), location.GetDegreesLongitude()
		if hasViewOnceAttachment(message) || location.GetIsLive() ||
			location.DegreesLatitude == nil || location.DegreesLongitude == nil || !validCoordinates(latitude, longitude) {
			return false
		}
		result.Kind = "location"
		result.Text = fmt.Sprintf("Localização\n%.6f, %.6f", latitude, longitude)
		if name := strings.TrimSpace(location.GetName()); name != "" {
			result.Text += "\n" + name
		}
		return true
	}
	attachment, kind, name := downloadInfo(message)
	if kind == "" {
		return false
	}
	media := &waE2E.Message{}
	switch content := attachment.(type) {
	case *waE2E.StickerMessage:
		media.StickerMessage = content
	case *waE2E.ImageMessage:
		media.ImageMessage = content
	case *waE2E.DocumentMessage:
		media.DocumentMessage = content
	case *waE2E.AudioMessage:
		media.AudioMessage = content
	case *waE2E.VideoMessage:
		media.VideoMessage = content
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
	case "audio":
		result.Text = "Áudio"
	case "voice":
		result.Text = "Mensagem de voz"
	case "video", "gif":
		result.Text = strings.TrimSpace(message.GetVideoMessage().GetCaption())
		if result.Text == "" {
			result.Text = "Vídeo"
			if kind == "gif" {
				result.Text = "GIF"
			}
		}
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
	store, owner, account := historyAccount(C.GoString(path))
	if account == nil || store == nil || owner == "" {
		return C.CString("Conecte a conta antes de enviar arquivos.")
	}
	account.Lock()
	client, ctx := account.client, account.context
	account.Unlock()
	if client == nil || !client.IsLoggedIn() {
		return C.CString("Conecte a conta antes de enviar arquivos.")
	}
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	seconds, changedAt, err := store.chatExpiry(ctx, owner, canonicalChat(ctx, client, jid).String())
	if err != nil {
		return C.CString("Não foi possível consultar o prazo da conversa.")
	}
	contextInfo := expiryContext(seconds, changedAt)
	filename := C.GoString(file)
	kind := C.GoString(kindName)
	viewOnce := kind == "image-once"
	if viewOnce {
		kind = "image"
	}
	if kind == "location" {
		location := parseLocation(filename)
		if location == nil {
			return C.CString("Digite latitude e longitude válidas, separadas por vírgula.")
		}
		location.ContextInfo = contextInfo
		return sendAttachment(ctx, account, client, jid, &waE2E.Message{LocationMessage: location})
	}
	info, err := os.Stat(filename)
	if err != nil || !info.Mode().IsRegular() || info.Size() < 1 || info.Size() > maxAttachmentBytes {
		return C.CString("Escolha um arquivo de até 20 MB.")
	}
	data, err := os.ReadFile(filename)
	if err != nil || len(data) == 0 || len(data) > maxAttachmentBytes {
		return C.CString("Não foi possível ler o arquivo.")
	}
	var config image.Config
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
	case "audio", "voice":
		mimeType = outgoingAudioMIME(data)
		if mimeType == "" {
			return C.CString("Escolha um áudio M4A, MP3, AAC ou Ogg Opus.")
		}
		if kind == "voice" && mimeType != "audio/ogg; codecs=opus" {
			return C.CString("Escolha uma mensagem de voz em Ogg Opus.")
		}
		mediaType = whatsmeow.MediaAudio
	case "video", "gif":
		if mimeType != "video/mp4" {
			return C.CString("Escolha um arquivo MP4.")
		}
		mediaType = whatsmeow.MediaVideo
	default:
		return C.CString("Tipo de anexo inválido.")
	}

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
			ContextInfo: contextInfo,
		}
		if !viewOnce {
			message.ImageMessage.JPEGThumbnail = photoThumbnail(data, config.Width, config.Height)
		}
	case "sticker":
		message.StickerMessage = &waE2E.StickerMessage{
			URL: proto.String(upload.URL), DirectPath: proto.String(upload.DirectPath), Mimetype: proto.String(mimeType),
			FileLength: proto.Uint64(upload.FileLength), FileSHA256: upload.FileSHA256, FileEncSHA256: upload.FileEncSHA256,
			MediaKey: upload.MediaKey, Width: proto.Uint32(512), Height: proto.Uint32(512), IsAnimated: proto.Bool(false),
			ContextInfo: contextInfo,
		}
	case "document":
		name := safeAttachmentName(filename)
		message.DocumentMessage = &waE2E.DocumentMessage{
			URL: proto.String(upload.URL), DirectPath: proto.String(upload.DirectPath), Mimetype: proto.String(mimeType),
			FileLength: proto.Uint64(upload.FileLength), FileSHA256: upload.FileSHA256, FileEncSHA256: upload.FileEncSHA256,
			MediaKey: upload.MediaKey, FileName: proto.String(name), Title: proto.String(name),
			ContextInfo: contextInfo,
		}
	case "audio", "voice":
		message.AudioMessage = &waE2E.AudioMessage{
			URL: proto.String(upload.URL), DirectPath: proto.String(upload.DirectPath), Mimetype: proto.String(mimeType),
			FileLength: proto.Uint64(upload.FileLength), FileSHA256: upload.FileSHA256, FileEncSHA256: upload.FileEncSHA256,
			MediaKey: upload.MediaKey, PTT: proto.Bool(kind == "voice"), ContextInfo: contextInfo,
		}
	case "video", "gif":
		message.VideoMessage = &waE2E.VideoMessage{
			URL: proto.String(upload.URL), DirectPath: proto.String(upload.DirectPath), Mimetype: proto.String(mimeType),
			FileLength: proto.Uint64(upload.FileLength), FileSHA256: upload.FileSHA256, FileEncSHA256: upload.FileEncSHA256,
			MediaKey: upload.MediaKey, GifPlayback: proto.Bool(kind == "gif"), ContextInfo: contextInfo,
		}
	}
	if viewOnce {
		message.ImageMessage.ViewOnce = proto.Bool(true)
		message = &waE2E.Message{ViewOnceMessageV2: &waE2E.FutureProofMessage{Message: message}}
	}
	return sendAttachment(ctx, account, client, jid, message)
}

func sendAttachment(ctx context.Context, account *accountSession, client *whatsmeow.Client, jid types.JID, message *waE2E.Message) *C.char {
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
	if expiration := messageExpiration(message); expiration > 0 {
		record.ExpiresAt = record.Time + int64(expiration)
	}
	if describeAttachment(&record, message) {
		account.saveMessages(client, nil, []chatMessage{record})
	}
	return nil
}

func (store *historyStore) attachmentReference(ctx context.Context, owner, chat, id string) ([]byte, int64, error) {
	var payload []byte
	var expiresAt int64
	err := store.db.QueryRowContext(ctx, `SELECT t.media, COALESCE(e.expires_at,0)
FROM texts t LEFT JOIN message_expiry e ON e.owner=t.owner AND e.chat=t.chat AND e.id=t.id
WHERE t.owner=? AND t.chat=? AND t.id=? AND (e.expires_at IS NULL OR e.expires_at>?)`,
		owner, chat, id, time.Now().Unix()).Scan(&payload, &expiresAt)
	return payload, expiresAt, err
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
	payload, expiresAt, err := store.attachmentReference(ctx, owner, C.GoString(chat), C.GoString(id))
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
	if (kind == "voice" || kind == "audio") && bytes.HasPrefix(data, []byte("OggS")) {
		wav, decodeErr := voicePlaybackWAV(ctx, data)
		if decodeErr != nil {
			return C.CString("Este áudio Ogg Opus não pôde ser preparado para reprodução.")
		}
		name, data = "audio.wav", wav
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
	prefix := "retrozap-media-"
	if expiresAt > 0 {
		if time.Now().Unix() >= expiresAt {
			return C.CString("Este anexo expirou.")
		}
		prefix = fmt.Sprintf("retrozap-media-expiring-%d-", expiresAt)
	}
	folder, err := os.MkdirTemp(C.GoString(cache), prefix)
	if err != nil {
		return C.CString("Não foi possível criar a prévia no iPod.")
	}
	file := filepath.Join(folder, name)
	if err := os.WriteFile(file, data, 0600); err != nil {
		os.Remove(folder)
		return C.CString("Não foi possível salvar a prévia no iPod.")
	}
	if expiresAt > 0 {
		remaining := time.Until(time.Unix(expiresAt, 0))
		if remaining <= 0 {
			_ = os.Remove(file)
			_ = os.Remove(folder)
			return C.CString("Este anexo expirou.")
		}
		time.AfterFunc(remaining, func() {
			_ = os.Remove(file)
			_ = os.Remove(folder)
		})
	}
	*result = C.CString(file)
	return nil
}
