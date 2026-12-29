let mint ~prefix =
  prefix
  ^ Base64.encode_string
      ~alphabet:Base64.uri_safe_alphabet
      ~pad:false
      (Mirage_crypto_rng.generate 32)

let hash secret = Digestif.SHA256.(to_raw_string (digest_string secret))
