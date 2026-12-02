# Mantis custody contracts

Mantis Studio uses these contracts to hold USDC and pay funded withdrawals on Elysium mainnet (chain ID 99901).

| Contract | Purpose |
| --- | --- |
| [CreditVault](https://elysium.kinetiq.xyz/address/0x9A08E11194e83a9e94a61DddB89727a3b030cFe8) | Holds user deposits and a separate reserve for holder CREDIT. |
| [CreditClaims](https://elysium.kinetiq.xyz/address/0x57Ce7b23c4E9c7e43237E0F90714579D7e743aD3) | Pays funded withdrawals to the wallet that owns the claim. |
| [DepositForwarder](https://elysium.kinetiq.xyz/address/0x000E54f814a4c22926b1f684Ff943215C03aca69) | The implementation for wallet-specific addresses that forward USDC to the vault. |

The [deployment manifest](deployments/elysium-mainnet.json) lists the USDC asset, contract addresses, and the finalized fee-source transaction.
