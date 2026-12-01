package chat.secretchat.admin;

import static org.springframework.http.HttpStatus.*;
import jakarta.servlet.http.HttpServletRequest;
import java.io.IOException;
import java.util.UUID;
import org.springframework.http.CacheControl;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.server.ResponseStatusException;
import tools.jackson.databind.JsonNode;

@RestController
@RequestMapping("/api/attachments/{id}")
class AttachmentController {
    record Reservation(JsonNode byteCount, UUID recipientAccountId, UUID groupId) {
        Attachments.Scope scope() {
            if (byteCount == null || !byteCount.isIntegralNumber() || !byteCount.canConvertToInt()) {
                throw new ResponseStatusException(BAD_REQUEST);
            }
            return new Attachments.Scope(byteCount.intValue(), recipientAccountId == null ? null : recipientAccountId.toString(),
                groupId == null ? null : groupId.toString());
        }
    }
    private final DirectoryService directory;
    private final Attachments attachments;
    AttachmentController(DirectoryService directory, Attachments attachments) {
        this.directory = directory;
        this.attachments = attachments;
    }
    @PutMapping(consumes=MediaType.APPLICATION_JSON_VALUE)
    @ResponseStatus(NO_CONTENT)
    void reserve(HttpServletRequest request, @PathVariable UUID id, @RequestBody Reservation body) {
        attachments.reserve(device(request), id.toString(), body.scope());
    }
    @PutMapping(value="/chunks/{index}",consumes=MediaType.APPLICATION_OCTET_STREAM_VALUE)
    @ResponseStatus(NO_CONTENT)
    void upload(HttpServletRequest request, @PathVariable UUID id, @PathVariable int index) throws IOException {
        var owner = device(request);
        if (request.getContentLengthLong() > Attachments.CHUNK_SIZE) throw new ResponseStatusException(CONTENT_TOO_LARGE);
        byte[] bytes = request.getInputStream().readNBytes(Attachments.CHUNK_SIZE + 1);
        if (bytes.length > Attachments.CHUNK_SIZE) throw new ResponseStatusException(CONTENT_TOO_LARGE);
        attachments.upload(owner, id.toString(), index, bytes);
    }
    @GetMapping(value="/chunks/{index}", produces=MediaType.APPLICATION_OCTET_STREAM_VALUE)
    ResponseEntity<byte[]> download(HttpServletRequest request, @PathVariable UUID id, @PathVariable int index) {
        var bytes = attachments.download(device(request), id.toString(), index);
        return ResponseEntity.ok().cacheControl(CacheControl.noStore()).contentType(MediaType.APPLICATION_OCTET_STREAM).body(bytes);
    }
    private DeviceIdentity device(HttpServletRequest request) { return directory.requireDevice(request.getHeader("Authorization")); }
}
