package chat.secretchat.admin;

import java.util.List;
import java.util.UUID;
import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/api/groups")
class GroupController {
    private final DirectoryService directory;
    private final GroupDirectory groups;
    private final DirectoryPrekeys prekeys;

    GroupController(DirectoryService directory, GroupDirectory groups, DirectoryPrekeys prekeys) {
        this.directory = directory;
        this.groups = groups;
        this.prekeys = prekeys;
    }

    @GetMapping
    List<GroupDirectory.Group> list(@RequestHeader(value="Authorization",required=false) String auth) {
        return groups.list(directory.requireDevice(auth));
    }

    @PostMapping
    GroupDirectory.Group create(@RequestHeader(value="Authorization",required=false) String auth,
                                @RequestBody GroupDirectory.Creation request) {
        return groups.create(directory.requireDevice(auth), request);
    }

    @GetMapping("/{id}/contacts")
    List<DirectoryService.Contact> contacts(@RequestHeader(value="Authorization",required=false) String auth, @PathVariable UUID id) {
        return groups.contacts(directory.requireDevice(auth), id.toString());
    }

    @PostMapping("/{id}/contacts/{peer}/prekeys")
    DirectoryPrekeys.Bundle claim(@RequestHeader(value="Authorization",required=false) String auth,
                                  @PathVariable UUID id, @PathVariable UUID peer) {
        return prekeys.claimInGroup(directory.requireDevice(auth), peer.toString(), id.toString());
    }
}
