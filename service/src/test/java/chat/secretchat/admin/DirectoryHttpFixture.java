package chat.secretchat.admin;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.AfterEach;
import org.springframework.context.ApplicationEventPublisher;
import org.springframework.transaction.support.TransactionTemplate;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.web.servlet.*;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import org.springframework.test.web.servlet.setup.MockMvcBuilders;
import org.springframework.web.context.WebApplicationContext;
import tools.jackson.databind.ObjectMapper;

abstract class DirectoryHttpFixture {
    @Autowired WebApplicationContext context;
    @Autowired ObjectMapper json;
    @Autowired JdbcTemplate db;
    @Autowired ApplicationEventPublisher events;
    @Autowired TransactionTemplate transactions;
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
}
