type 'state t =
  | Groups of {
      groups : string list;
      credential : 'state Oauth2_htp_secret.t option;
    }
  | Refused
