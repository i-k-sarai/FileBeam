/// ICE server configuration.
/// Keep TURN config here so adding TURN later requires no other changes.
final Map<String, dynamic> iceConfig = {
  'iceServers': [
    {'urls': 'stun:stun.cloudflare.com:3478'},
    {'urls': 'stun:stun.l.google.com:19302'},
  ],
};
