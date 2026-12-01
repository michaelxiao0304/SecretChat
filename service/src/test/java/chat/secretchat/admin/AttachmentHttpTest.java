package chat.secretchat.admin;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.ResultActions;

@SpringBootTest(properties={"secretchat.admin.password=test-only","secretchat.mailbox.initial-delay-ms=3600000",
    "secretchat.attachments.account-count=3","secretchat.attachments.account-bytes=33554488",
    "secretchat.attachments.global-count=4","secretchat.attachments.global-bytes=33554900",
    "spring.datasource.url=${SECRETCHAT_TEST_DB_URL:jdbc:h2:mem:attachments_http;MODE=MySQL;DATABASE_TO_LOWER=TRUE}",
    "spring.datasource.username=${SECRETCHAT_TEST_DB_USERNAME:sa}","spring.datasource.password=${SECRETCHAT_TEST_DB_PASSWORD:}"})
@ActiveProfiles("local")
class AttachmentHttpTest extends DirectoryHttpFixture {
    @Autowired Attachments attachments;
    @Autowired AttachmentController controller;
    @BeforeEach void clearTestQueue() { db.update("DELETE FROM attachment_manifest"); }
    static final int CHUNK = 512 * 1024, MAX = 16 * 1024 * 1024 + 28;
    final String attachment = id(), path = "/api/attachments/" + attachment;
    Map<String,Object> direct(int bytes, User recipient) { return Map.of("byteCount",bytes,"recipientAccountId",recipient.id()); }
    Map<String,Object> shared(int bytes) { return Map.of("byteCount",bytes,"groupId",group); }
    ResultActions reserve(User u, String key, Object args) throws Exception { return call(u,put("/api/attachments/"+key),args); }
    ResultActions write(User u, int index, byte[] bytes) throws Exception {
        return call(u,put(path+"/chunks/"+index).contentType(MediaType.APPLICATION_OCTET_STREAM).content(bytes),null);
    }
    ResultActions read(User u, int index) throws Exception { return call(u,get(path+"/chunks/"+index),null); }
    void block(User by, User peer, boolean on) throws Exception {
        String route="/api/contacts/"+peer.id()+"/block";
        call(by,on?put(route):delete(route),null).andExpect(status().isNoContent());
    }
    @Test void immutableManifestAndChunksSupportReorderedUploadsAndRetries() throws Exception {
        var args=direct(CHUNK+28,bob);
        reserve(owner,attachment,args).andExpect(status().isNoContent());
        reserve(owner,attachment,args).andExpect(status().isNoContent());
        reserve(owner,attachment,direct(CHUNK+29,bob)).andExpect(status().isConflict());
        reserve(owner,attachment,direct(CHUNK+28,carol)).andExpect(status().isConflict());
        var head=new byte[CHUNK];
        var tail=new byte[28]; Arrays.fill(tail,(byte)17);
        read(bob,0).andExpect(status().isNotFound());
        write(owner,1,tail).andExpect(status().isNoContent());
        write(owner,0,head).andExpect(status().isNoContent());
        write(owner,1,tail).andExpect(status().isNoContent());
        write(owner,1,new byte[28]).andExpect(status().isConflict());
        read(bob,1).andExpect(status().isOk()).andExpect(content().bytes(tail))
            .andExpect(content().contentType(MediaType.APPLICATION_OCTET_STREAM))
            .andExpect(header().string("Cache-Control",org.hamcrest.Matchers.containsString("no-store")));
        read(owner,0).andExpect(status().isOk()).andExpect(content().bytes(head));
    }
    @Test void checkBearerShapeUnknownMetadataAndAllChunkBoundaries() throws Exception {
        api.perform(put(path).contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsBytes(direct(28,bob))))
            .andExpect(status().isUnauthorized());
        api.perform(put(path+"/chunks/0").contentType(MediaType.APPLICATION_OCTET_STREAM).content(new byte[28]))
            .andExpect(status().isUnauthorized());
        api.perform(get(path+"/chunks/0")).andExpect(status().isUnauthorized());
        for (Object invalid:List.of(direct(27,bob),direct(MAX+1,bob),Map.of("byteCount",28),Map.of("byteCount",28.75,"recipientAccountId",bob.id()),
            Map.of("byteCount","28","recipientAccountId",bob.id()),
            Map.of("byteCount",28,"groupId",group,"recipientAccountId",bob.id()),
            Map.of("recipientAccountId",bob.id()),Map.of("byteCount",28,"recipientAccountId",bob.id(),"name","private.jpg"))) {
            reserve(owner,attachment,invalid).andExpect(status().isBadRequest());
        }
        reserve(owner,attachment,direct(28,owner)).andExpect(status().isBadRequest());
        reserve(owner,attachment,direct(28,stranger)).andExpect(status().isNotFound());
        reserve(owner,attachment,shared(28)).andExpect(status().isNotFound());
        reserve(owner,attachment,direct(MAX,bob)).andExpect(status().isNoContent());
        write(owner,0,new byte[CHUNK-1]).andExpect(status().isBadRequest());
        write(owner,0,new byte[CHUNK+1]).andExpect(status().is(413));
        write(owner,-1,new byte[0]).andExpect(status().isBadRequest());
        write(owner,33,new byte[0]).andExpect(status().isBadRequest());
        write(owner,32,new byte[29]).andExpect(status().isBadRequest());
        write(owner,32,new byte[28]).andExpect(status().isNoContent());
        call(owner,put(path+"/chunks/0").contentType(MediaType.IMAGE_JPEG).content(new byte[1]),null).andExpect(status().isUnsupportedMediaType());
        read(owner,33).andExpect(status().isBadRequest());
    }
    @Test void uploadsWithoutContentLengthStillBoundTheStreamAtOneChunk() throws Exception {
        reserve(owner,attachment,direct(CHUNK,bob)).andExpect(status().isNoContent());
        var request = new org.springframework.mock.web.MockHttpServletRequest() {
            @Override public long getContentLengthLong() { return -1; }
        };
        request.addHeader("Authorization","Bearer "+owner.token());
        request.setContent(new byte[CHUNK+1]);
        org.assertj.core.api.Assertions.assertThatExceptionOfType(org.springframework.web.server.ResponseStatusException.class)
            .isThrownBy(() -> controller.upload(request,java.util.UUID.fromString(attachment),0))
            .matches(e -> e.getStatusCode().value()==413);
        read(owner,0).andExpect(status().isNotFound());
        request.setContent(new byte[CHUNK]);
        controller.upload(request,java.util.UUID.fromString(attachment),0);
        read(bob,0).andExpect(status().isOk()).andExpect(content().bytes(new byte[CHUNK]));
        write(owner,1,new byte[0]).andExpect(status().isBadRequest());
    }

    @Test void peersCannotOverwriteAndBothBlockDirectionsRevokeAccess() throws Exception {
        var args=direct(28,bob);
        reserve(owner,attachment,args).andExpect(status().isNoContent());
        reserve(bob,attachment,direct(28,owner)).andExpect(status().isNotFound());
        write(owner,0,new byte[28]).andExpect(status().isNoContent());
        write(bob,0,new byte[28]).andExpect(status().isNotFound());
        read(stranger,0).andExpect(status().isNotFound());
        for (var by:List.of(owner,bob)) {
            var peer=by.equals(owner)?bob:owner;
            block(by,peer,true);
            read(bob,0).andExpect(status().isNotFound());
            read(owner,0).andExpect(status().isOk());
            write(owner,0,new byte[28]).andExpect(status().isNotFound());
            reserve(owner,id(),args).andExpect(status().isNotFound());
            block(by,peer,false);
            read(bob,0).andExpect(status().isOk());
        }
    }
    @Test void fixedGroupAudienceIncludesNonFriendsAndExcludesBlockedAndOutsiders() throws Exception {
        createGroup(group);
        block(owner,bob,true);
        reserve(bob,attachment,shared(28)).andExpect(status().isNoContent());
        write(bob,0,new byte[28]).andExpect(status().isNoContent());
        read(bob,0).andExpect(status().isOk());
        read(carol,0).andExpect(status().isOk());
        read(owner,0).andExpect(status().isNotFound());
        block(owner,bob,false);
        read(owner,0).andExpect(status().isNotFound());
        read(stranger,0).andExpect(status().isNotFound());
        reserve(stranger,id(),shared(28)).andExpect(status().isNotFound());
        write(carol,0,new byte[28]).andExpect(status().isNotFound());
        call(carol,delete("/api/accounts/me"),null).andExpect(status().isNoContent());
        read(bob,0).andExpect(status().isNotFound());
    }
    @Test void postReservationBlocksAndDeviceReplacementApplyToGroupDownloads() throws Exception {
        createGroup(group);
        reserve(owner,attachment,shared(28)).andExpect(status().isNoContent());
        write(owner,0,new byte[28]).andExpect(status().isNoContent());
        for (var by:List.of(owner,bob)) {
            var peer=by.equals(owner)?bob:owner;
            block(by,peer,true);
            read(bob,0).andExpect(status().isNotFound());
            read(carol,0).andExpect(status().isOk());
            block(by,peer,false);
        }
        User replacement=replaceDevice(bob);
        read(bob,0).andExpect(status().isUnauthorized());
        read(replacement,0).andExpect(status().isNotFound());
        read(carol,0).andExpect(status().isOk());
        call(owner,delete("/api/accounts/me"),null).andExpect(status().isNoContent());
        read(carol,0).andExpect(status().isNotFound());
        assertThat(count("attachment_chunk")).isZero();
    }

    private User replaceDevice(User user) {
        var replacement=new User(user.id(),id(),DirectorySecrets.token());
        transactions.executeWithoutResult(status -> {
            events.publishEvent(new DeviceRetired(user.id(),user.device()));
            db.update("DELETE FROM sc_directory.devices WHERE device_id=?",user.device());
            db.update("INSERT INTO sc_directory.devices(device_id,account_id,token_hash,identity_key,signed_prekey) VALUES (?,?,?,?,?)",
                replacement.device(),user.id(),DirectorySecrets.digest(replacement.token()),new byte[]{3},new byte[]{4});
        });
        return replacement;
    }

    @Test void retiringDirectRecipientRemovesStoredAndPartialCiphertext() throws Exception {
        reserve(owner,attachment,direct(CHUNK+28,bob)).andExpect(status().isNoContent());
        write(owner,1,new byte[28]).andExpect(status().isNoContent());
        var replacement=replaceDevice(bob);
        read(replacement,1).andExpect(status().isNotFound());
        read(owner,1).andExpect(status().isNotFound());
        assertThat(count("attachment_reader")).isZero();
        assertThat(count("attachment_chunk")).isZero();
    }

    private int count(String table) { return db.queryForObject("SELECT COUNT(*) FROM "+table,Integer.class); }

    @Test void reservationsDoNotExtendTtlAndExpiryCascadesAcrossAllChunksAndReaders() throws Exception {
        var args=direct(28,bob);
        long before=System.currentTimeMillis();
        reserve(owner,attachment,args).andExpect(status().isNoContent());
        String expirySql="SELECT expires_ms FROM attachment_manifest WHERE attachment_id=?";
        long expires=db.queryForObject(expirySql,Long.class,attachment);
        long ttl=java.time.Duration.ofDays(14).toMillis();
        assertThat(expires).isBetween(before+ttl,System.currentTimeMillis()+ttl);
        reserve(owner,attachment,args).andExpect(status().isNoContent());
        write(owner,0,new byte[28]).andExpect(status().isNoContent());
        assertThat(db.queryForObject(expirySql,Long.class,attachment)).isEqualTo(expires);
        db.update("UPDATE attachment_manifest SET expires_ms=0 WHERE attachment_id=?",attachment);
        reserve(owner,attachment,args).andExpect(status().isNotFound());
        write(owner,0,new byte[28]).andExpect(status().isNotFound());
        read(owner,0).andExpect(status().isNotFound());
        read(bob,0).andExpect(status().isNotFound());
        reserve(owner,id(),args).andExpect(status().isNoContent());
        attachments.expire();
        attachments.expire();
        assertThat(count("attachment_manifest")).isOne();
        assertThat(count("attachment_reader")).isOne();
        assertThat(count("attachment_chunk")).isZero();
    }

    @Test void outstandingByteAndCountBudgetsIncludeIncompleteReservationsAndExcludeRetries() throws Exception {
        String second=id();
        reserve(owner,attachment,direct(MAX,bob)).andExpect(status().isNoContent());
        reserve(owner,second,direct(MAX,bob)).andExpect(status().isNoContent());
        reserve(owner,second,direct(MAX,bob)).andExpect(status().isNoContent());
        reserve(owner,id(),direct(28,bob)).andExpect(status().isTooManyRequests());
        connect(carol,stranger);
        reserve(carol,id(),direct(412,stranger)).andExpect(status().isNoContent());
        reserve(carol,id(),direct(28,stranger)).andExpect(status().isTooManyRequests());
    }

    @Test void manifestCountLimitsAlsoBoundTinyFiles() throws Exception {
        connect(carol,stranger);
        for (int n=0;n<3;n++) reserve(owner,id(),direct(28,bob)).andExpect(status().isNoContent());
        reserve(owner,id(),direct(28,bob)).andExpect(status().isTooManyRequests());
        reserve(carol,id(),direct(28,stranger)).andExpect(status().isNoContent());
        reserve(carol,id(),direct(28,stranger)).andExpect(status().isTooManyRequests());
    }

    private List<Integer> race(Callable<ResultActions> first, Callable<ResultActions> second) throws Exception {
        var pool=Executors.newFixedThreadPool(2);
        var start=new CountDownLatch(1);
        try {
            var futures=List.of(first,second).stream().map(call -> pool.submit(() -> {
                start.await();
                return call.call().andReturn().getResponse().getStatus();
            })).toList();
            start.countDown();
            return List.of(futures.get(0).get(10,TimeUnit.SECONDS),futures.get(1).get(10,TimeUnit.SECONDS));
        } finally { pool.shutdownNow(); }
    }

    @Test void concurrentIndependentOwnersCannotOverbookTheSharedByteBudget() throws Exception {
        connect(carol,stranger);
        reserve(owner,id(),direct(MAX,bob)).andExpect(status().isNoContent());
        assertThat(race(() -> reserve(owner,id(),direct(MAX,bob)),() -> reserve(carol,id(),direct(MAX,stranger))))
            .containsExactlyInAnyOrder(204,429);
        assertThat(count("attachment_manifest")).isEqualTo(2);
    }

    @Test void simultaneousManifestAndChunkRetriesPreserveOneImmutableValue() throws Exception {
        var args=direct(28,bob);
        assertThat(race(() -> reserve(owner,attachment,args),() -> reserve(owner,attachment,args))).containsExactly(204,204);
        assertThat(count("attachment_manifest")).isOne();
        byte[] one=new byte[28], two=new byte[28]; Arrays.fill(two,(byte)2);
        var result=race(() -> write(owner,0,one),() -> write(owner,0,two));
        assertThat(result).containsExactlyInAnyOrder(204,409);
        read(bob,0).andExpect(content().bytes(result.get(0)==204?one:two));
        assertThat(count("attachment_chunk")).isOne();
    }
}
