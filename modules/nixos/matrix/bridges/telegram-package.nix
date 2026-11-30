# mautrix-telegram Go rewrite (bridgev2), built with goolm; nixpkgs only has the legacy Python 0.15.3.
#
# Own package rather than the upstream OCI image (user decision, S04b, 2026-11-16): upstream images link
# libolm, this one shares the preStart/registration path of the other bridges and builds in VM tests
# without a runtime image pull. Same shape as nixpkgs' mautrix-whatsapp. Drop it for the nixpkgs package
# once NixOS/nixpkgs#510662 (Go mautrix-telegram) lands; until then bump it with the monthly nixpkgs update.
{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:

buildGoModule rec {
  pname = "mautrix-telegram";
  version = "26.10";
  tag = "v0.2610.0";

  src = fetchFromGitHub {
    owner = "mautrix";
    repo = "telegram";
    inherit tag;
    hash = "sha256-2oHtqtpFhNr+v49nMSe33RGDj+MQV2D/+8JX+YYWi+0=";
  };

  vendorHash = "sha256-JbnlJnCtIKC3rpO2mBa7DvEFeWuq9tpvN9H+MoQ5VV0=";

  subPackages = [ "cmd/mautrix-telegram" ];
  tags = [ "goolm" ];
  ldflags = [
    "-s"
    "-w"
    "-X"
    "main.Tag=${tag}"
  ];

  meta = {
    homepage = "https://github.com/mautrix/telegram";
    description = "Matrix-Telegram puppeting bridge (Go, bridgev2)";
    license = lib.licenses.agpl3Plus;
    mainProgram = "mautrix-telegram";
  };
}
