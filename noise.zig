//! Responder for the worker's Noise XX link (core/src/machine/link.ts).
const std = @import("std");
const crypto = std.crypto;
const Dh = crypto.dh.X25519;
const Ed = crypto.sign.Ed25519;
const Gcm = crypto.aead.aes_gcm.Aes256Gcm;
const Hmac = crypto.auth.hmac.sha2.HmacSha256;
const Key = [32]u8;
const Text = []const u8;

fn derive(chain: Key, material: Text) [2]Key {
    var temp: Key = undefined;
    var result: [2]Key = undefined;
    Hmac.create(&temp, material, &chain);
    Hmac.create(&result[0], &.{1}, &temp);
    Hmac.create(&result[1], &(result[0] ++ [_]u8{2}), &temp);
    return result;
}

pub const Cipher = struct {
    key: Key,
    counter: u64 = 0,
    fn nonce(self: Cipher) [12]u8 {
        var bytes = [_]u8{0} ** 12;
        std.mem.writeInt(u64, bytes[4..], self.counter, .big);
        return bytes;
    }
    fn advance(self: *Cipher) void {
        self.counter += 1;
        if (self.counter % (1 << 20) == 0) {
            const reserved = Cipher{ .key = self.key, .counter = std.math.maxInt(u64) };
            var tag: [16]u8 = undefined;
            Gcm.encrypt(&self.key, &tag, &@as(Key, @splat(0)), "", reserved.nonce(), reserved.key);
        }
    }
    pub fn seal(self: *Cipher, dest: []u8, data: Text, ad: Text) void {
        Gcm.encrypt(dest[0..data.len], dest[data.len..][0..16], data, ad, self.nonce(), self.key);
        self.advance();
    }
    pub fn open(self: *Cipher, dest: []u8, data: Text, ad: Text) !void {
        if (data.len != dest.len + 16) return error.Invalid;
        try Gcm.decrypt(dest, data[0..dest.len], data[dest.len..][0..16].*, ad, self.nonce(), self.key);
        self.advance();
    }
};

pub const Handshake = struct {
    h: Key,
    chain: Key,
    ephemeral: Dh.KeyPair,
    cipher: Cipher = undefined,

    fn mix(self: *Handshake, data: Text) void {
        var hash = crypto.hash.sha2.Sha256.init(.{});
        hash.update(&self.h);
        hash.update(data);
        hash.final(&self.h);
    }
    fn exchange(self: *Handshake, local: Dh.KeyPair, remote: Key) !void {
        const shared = try Dh.scalarmult(local.secret_key, remote);
        const keys = derive(self.chain, &shared);
        self.chain = keys[0];
        self.cipher = .{ .key = keys[1] };
    }
    pub fn respond(self: *Handshake, io: std.Io, identity: Ed.KeyPair, first: Text) ![192]u8 {
        if (first.len != 32) return error.Invalid;
        var protocol: Key = @splat(0);
        const name = "Noise_XX_25519_AESGCM_SHA256";
        @memcpy(protocol[0..name.len], name);
        self.* = .{ .h = protocol, .chain = protocol, .ephemeral = Dh.KeyPair.generate(io) };
        self.mix("opencode-link-v1");
        self.mix(first);
        self.mix("");
        const local = Dh.KeyPair.generate(io);
        const signature = try identity.sign(&("opencode-link-v1/home:".* ++ local.public_key ++ self.h), null);
        var reply: [192]u8 = undefined;
        reply[0..32].* = self.ephemeral.public_key;
        self.mix(reply[0..32]);
        try self.exchange(self.ephemeral, first[0..32].*);
        self.cipher.seal(reply[32..80], &local.public_key, &self.h);
        self.mix(reply[32..80]);
        try self.exchange(local, first[0..32].*);
        self.cipher.seal(reply[80..], &(identity.public_key.toBytes() ++ signature.toBytes()), &self.h);
        self.mix(reply[80..]);
        return reply;
    }
    pub const Accepted = struct { worker: Key, secret: ?Key, send: Cipher, receive: Cipher };
    pub fn finish(self: *Handshake, third: Text) !Accepted {
        if (third.len != 193) return error.Invalid;
        const h2 = self.h;
        var remote: Key = undefined;
        try self.cipher.open(&remote, third[0..48], &self.h);
        self.mix(third[0..48]);
        try self.exchange(self.ephemeral, remote);
        var payload: [129]u8 = undefined;
        defer crypto.secureZero(u8, &payload);
        try self.cipher.open(&payload, third[48..], &self.h);
        const worker = try Ed.PublicKey.fromBytes(payload[0..32].*);
        const signature = Ed.Signature.fromBytes(payload[32..96].*);
        try signature.verifyStrict(&("opencode-link-v1/machine:".* ++ remote ++ h2), worker);
        const join = payload[97..].*;
        if (payload[96] > 1 or (payload[96] == 0 and !std.mem.allEqual(u8, &join, 0))) return error.Invalid;
        const keys = derive(self.chain, "");
        return .{ .worker = worker.toBytes(), .secret = if (payload[96] == 1) join else null, .receive = .{ .key = keys[0] }, .send = .{ .key = keys[1] } };
    }
};
