package chat.secretchat.admin;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.AfterEach;
import org.springframework.context.ApplicationEventPublisher;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.transaction.support.TransactionTemplate;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.*;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.test.web.servlet.setup.MockMvcBuilders;
import org.springframework.web.context.WebApplicationContext;
import tools.jackson.databind.ObjectMapper;

@SpringBootTest(properties={"secretchat.admin.password=test-only", "secretchat.mailbox.initial-delay-ms=3600000",
    "spring.datasource.url=${SECRETCHAT_TEST_DB_URL:jdbc:h2:mem:group_http;MODE=MySQL;DATABASE_TO_LOWER=TRUE}",
    "spring.datasource.username=${SECRETCHAT_TEST_DB_USERNAME:sa}", "spring.datasource.password=${SECRETCHAT_TEST_DB_PASSWORD:}"})
@ActiveProfiles("local")
class GroupHttpTest {
    @Autowired WebApplicationContext context;
    @Autowired ObjectMapper json;
    @Autowired JdbcTemplate db;
    @Autowired ApplicationEventPublisher events;
    @Autowired TransactionTemplate transactions;
    @Autowired MailboxMaintenance maintenance;
    @MockitoBean DeliveryProviders providers;
    MockMvc api;
    record User(String id, String device, String token) {}
    User owner, bob, carol, stranger;
    String group = id();
    static String id() { return UUID.randomUUID().toString(); }
    @BeforeEach void setUp() {
        IsolatedDatabase.resetDirectory(db);
        api = MockMvcBuilders.webAppContextSetup(context).build();
        owner = user(); bob = user(); carol = user(); stranger = user();
        connect(owner,bob); connect(owner,carol);
    }
    @AfterEach void retireTestDevices() {
        transactions.executeWithoutResult(status -> {
            for (var user : List.of(owner, bob, carol, stranger)) {
                events.publishEvent(new DeviceRetired(user.id(), user.device()));
            }
            IsolatedDatabase.resetDirectory(db);
        });
    }
    User user() {
        var user = new User(id(),id(),DirectorySecrets.token());
        db.update("INSERT INTO sc_directory.accounts(account_id,email) VALUES (?,?)",user.id(),user.id()+"@example.test");
        db.update("INSERT INTO sc_directory.devices(device_id,account_id,token_hash,identity_key,signed_prekey) VALUES (?,?,?,?,?)",
            user.device(),user.id(),DirectorySecrets.digest(user.token()),new byte[]{1},new byte[]{2});
        return user;
    }
    void connect(User a, User b) {
        var ids = List.of(a.id(),b.id()).stream().sorted().toList();
        db.update("INSERT INTO sc_directory.contacts(first_id,second_id) VALUES (?,?)",ids.get(0),ids.get(1));
    }
    ResultActions call(User user, MockHttpServletRequestBuilder request, Object body) throws Exception {
        if (body != null) request.contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsBytes(body));
        return api.perform(request.header("Authorization","Bearer "+user.token()).header("X-SecretChat-Groups","1"));
    }
    ResultActions create(User creator, String groupId, String title, String... members) throws Exception {
        return call(creator,post("/api/groups"),Map.of("id",groupId,"title",title,"members",List.of(members)));
    }
    void createGroup(String groupId) throws Exception {
        create(owner,groupId," 好友 ",owner.id(),bob.id(),carol.id()).andExpect(status().isOk())
            .andExpect(jsonPath("$.id").value(groupId)).andExpect(jsonPath("$.title").value("好友"))
            .andExpect(jsonPath("$.ownerId").value(owner.id())).andExpect(jsonPath("$.members.length()").value(3));
    }
    ResultActions send(User sender, User peer, String groupId, String message, long expires, String ciphertext) throws Exception {
        var body = new java.util.HashMap<String,Object>(Map.of("recipientAccountId",peer.id(),"recipientDeviceId",peer.device(),
            "messageId",message,"expiresAtMs",expires,"ciphertext",ciphertext));
        if (groupId != null) body.put("groupId",groupId);
        return call(sender,post("/api/mailbox/envelopes"),body);
    }
    String ref(ResultActions action) throws Exception {
        return json.readTree(action.andExpect(status().isAccepted()).andReturn().getResponse().getContentAsString()).get("reference").asString();
    }
    @Test void createIsIdempotentAndMembershipIsPrivate() throws Exception {
        createGroup(group);
        create(owner,group,"好友",carol.id(),owner.id(),bob.id()).andExpect(status().isOk());
        create(owner,group,"修改",owner.id(),bob.id(),carol.id()).andExpect(status().isConflict());
        call(bob,get("/api/groups"),null).andExpect(jsonPath("$[0].id").value(group));
        call(stranger,get("/api/groups"),null).andExpect(jsonPath("$.length()").value(0));
        call(stranger,get("/api/groups/"+group+"/contacts"),null).andExpect(status().isNotFound());
        call(bob,get("/api/groups/"+group+"/contacts"),null).andExpect(jsonPath("$.length()").value(2));
        api.perform(get("/api/groups")).andExpect(status().isUnauthorized());
    }
    @Test void creationValidatesSizeNamesAndUnblockedFriends() throws Exception {
        create(owner,group,"a",owner.id(),bob.id()).andExpect(status().isBadRequest());
        create(owner,group,"a",owner.id(),bob.id(),bob.id()).andExpect(status().isBadRequest());
        create(owner,group,"a",carol.id(),bob.id(),stranger.id()).andExpect(status().isBadRequest());
        create(owner,group,"\na",owner.id(),bob.id(),carol.id()).andExpect(status().isBadRequest());
        create(owner,group,"a".repeat(65),owner.id(),bob.id(),carol.id()).andExpect(status().isBadRequest());
        create(owner,group,"a",owner.id(),bob.id(),stranger.id()).andExpect(status().isNotFound());
        call(carol,put("/api/contacts/"+owner.id()+"/block"),null).andExpect(status().isNoContent());
        create(owner,group,"a",owner.id(),bob.id(),carol.id()).andExpect(status().isNotFound());
    }
    @Test void scopedMailboxAndPrekeysRespectMembershipWithoutUnlockingDirectMessages() throws Exception {
        String second = id(), message = id();
        createGroup(group); createGroup(second);
        call(carol,post("/api/keys/one-time"),Map.of("keys",List.of(Map.of("id",7,"material","AQ==")))).andExpect(status().isOk());
        var route="/api/groups/"+group+"/contacts/"+carol.id()+"/prekeys";
        call(stranger,post(route),null).andExpect(status().isNotFound());
        call(bob,post("/api/contacts/"+carol.id()+"/prekeys"),null).andExpect(status().isNotFound());
        call(bob,post(route),null).andExpect(status().isOk()).andExpect(jsonPath("$.oneTimePrekey.id").value(7));
        call(bob,post(route),null).andExpect(jsonPath("$.oneTimePrekey").isEmpty());
        long expires=System.currentTimeMillis()+3600000;
        send(bob,carol,null,message,expires,"AQ==").andExpect(status().isNotFound());
        send(stranger,carol,group,message,expires,"AQ==").andExpect(status().isNotFound());
        String first=ref(send(bob,carol,group,message,expires,"AQ=="));
        assertThat(ref(send(bob,carol,group,message,expires,"AQ=="))).isEqualTo(first);
        send(bob,carol,group,message,expires,"Ag==").andExpect(status().isConflict());
        assertThat(ref(send(bob,carol,second,message,expires,"Ag=="))).isNotEqualTo(first);
        call(carol,get("/api/mailbox/envelopes/"+first),null).andExpect(jsonPath("$.groupId").value(group))
            .andExpect(jsonPath("$.messageId").value(message));
        String direct = ref(send(owner,bob,null,message,expires,"AQ=="));
        String grouped = ref(send(owner,bob,group,message,expires,"AQ=="));
        assertThat(direct).isNotEqualTo(grouped);
        call(bob,get("/api/mailbox/envelopes/"+direct),null).andExpect(jsonPath("$.groupId").doesNotExist());
        call(bob,get("/api/mailbox/envelopes?limit=20"),null).andExpect(jsonPath("$.envelopes.length()").value(2));
        call(bob,put("/api/contacts/"+owner.id()+"/block"),null).andExpect(status().isNoContent());
        call(bob,get("/api/mailbox/envelopes/"+grouped),null).andExpect(status().isNotFound());
        var roster = call(owner,get("/api/groups/"+group+"/contacts"),null).andExpect(status().isOk())
            .andReturn().getResponse().getContentAsByteArray();
        var peers = json.readValue(roster, DirectoryService.Contact[].class);
        assertThat(peers).filteredOn(peer -> peer.accountId().equals(bob.id())).singleElement()
            .matches(DirectoryService.Contact::blocked);
        send(bob,owner,group,id(),expires,"AQ==").andExpect(status().isNotFound());
        send(owner,bob,group,id(),expires,"AQ==").andExpect(status().isNotFound());
    }
    @Test void reverseBlockAfterSubmissionSuppressesPendingGroupPush() throws Exception {
        createGroup(group);
        String token = "a0".repeat(32);
        call(bob,put("/api/mailbox/push-token"),Map.of("token",token)).andExpect(status().isNoContent());
        String pending = ref(send(owner,bob,group,id(),System.currentTimeMillis()+3600000,"AQ=="));
        call(owner,put("/api/contacts/"+bob.id()+"/block"),null).andExpect(status().isNoContent());
        maintenance.push();
        org.mockito.Mockito.verify(providers,org.mockito.Mockito.never()).sendPush(
            org.mockito.ArgumentMatchers.eq(token),org.mockito.ArgumentMatchers.eq(pending),org.mockito.ArgumentMatchers.anyString());
        assertThat(db.queryForObject("SELECT push_due_ms FROM mailbox_delivery WHERE envelope_ref=?",Long.class,pending)).isNull();
    }

    @Test void legacyClientsCannotReadOrAcknowledgeGroupEnvelopes() throws Exception {
        createGroup(group);
        long expiry=System.currentTimeMillis()+3600000;
        String groupRef=ref(send(owner,bob,group,id(),expiry,"AQ=="));
        String bearer="Bearer "+bob.token();
        api.perform(get("/api/mailbox/envelopes").header("Authorization",bearer))
            .andExpect(jsonPath("$.envelopes.length()").value(0)).andExpect(jsonPath("$.through").value(0));
        api.perform(get("/api/mailbox/envelopes/"+groupRef).header("Authorization",bearer)).andExpect(status().isNotFound());
        api.perform(post("/api/mailbox/envelopes/"+groupRef+"/ack").header("Authorization",bearer)).andExpect(status().isNotFound());
        String direct=ref(send(owner,bob,null,id(),expiry,"Ag=="));
        api.perform(get("/api/mailbox/envelopes").header("Authorization",bearer))
            .andExpect(jsonPath("$.envelopes.length()").value(1)).andExpect(jsonPath("$.envelopes[0].reference").value(direct));
        call(bob,get("/api/mailbox/envelopes?after=0"),null).andExpect(jsonPath("$.envelopes.length()").value(2));
        call(bob,post("/api/mailbox/envelopes/"+groupRef+"/ack"),null).andExpect(status().isNoContent());
    }

    @Test void sizeAndPerMemberQuotaIncludeExistingGroupRetries() throws Exception {
        var many=new java.util.ArrayList<String>(); many.add(owner.id());
        for (int n=0;n<32;n++) many.add(id());
        create(owner,group,"大群",many.toArray(String[]::new)).andExpect(status().isBadRequest());
        createGroup(group);
        for (int n=1;n<128;n++) {
            String key=id();
            db.update("INSERT INTO sc_directory.group_ids(group_id) VALUES (?)",key);
            db.update("INSERT INTO sc_directory.chat_groups(group_id,owner_id,title) VALUES (?,?,?)",key,bob.id(),"名");
            db.update("INSERT INTO sc_directory.group_members(group_id,account_id) VALUES (?,?)",key,bob.id());
        }
        createGroup(group);
        create(owner,id(),"另一群",owner.id(),bob.id(),carol.id()).andExpect(status().isTooManyRequests());
    }

    @Test void closingAMemberDissolvesFixedGroupsAndCleansOtherMembersPendingGroupMessages() throws Exception {
        createGroup(group);
        String ref=ref(send(owner,bob,group,id(),System.currentTimeMillis()+3600000,"AQ=="));
        call(carol,delete("/api/accounts/me"),null).andExpect(status().isNoContent());
        call(bob,get("/api/groups"),null).andExpect(jsonPath("$.length()").value(0));
        call(bob,get("/api/mailbox/envelopes/"+ref),null).andExpect(status().isNotFound());
        connect(owner,stranger);
        create(owner,group,"新群",owner.id(),bob.id(),stranger.id()).andExpect(status().isConflict());
    }
}
