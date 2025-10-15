;; CarbonFarm - Incentive Payments Contract
;; Manages token distribution and rewards for carbon capture

;; ====================
;; CONSTANTS AND ERROR CODES
;; ====================

;; Error codes
(define-constant ERR-NOT-AUTHORIZED (err u200))
(define-constant ERR-INSUFFICIENT-BALANCE (err u201))
(define-constant ERR-PAYMENT-NOT-FOUND (err u202))
(define-constant ERR-ALREADY-CLAIMED (err u203))
(define-constant ERR-CLAIM-PERIOD-EXPIRED (err u204))
(define-constant ERR-MINIMUM-THRESHOLD-NOT-MET (err u205))
(define-constant ERR-INVALID-AMOUNT (err u206))
(define-constant ERR-TOKEN-TRANSFER-FAILED (err u207))
(define-constant ERR-VESTING-NOT-COMPLETE (err u208))
(define-constant ERR-INVALID-PARAMETERS (err u209))

;; Contract constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant TOKEN-NAME "CARBON")
(define-constant TOKEN-SYMBOL "CARB")
(define-constant TOKEN-DECIMALS u6)
(define-constant TOTAL-SUPPLY u100000000000000) ;; 100 million tokens with 6 decimals
(define-constant CARBON-TO-TOKEN-RATE u10000000) ;; 10 tokens per ton CO2 (with 6 decimals)
(define-constant MINIMUM-CARBON-THRESHOLD u100) ;; Minimum 100 ppm carbon capture for rewards
(define-constant BONUS-MULTIPLIER u150) ;; 50% bonus for exceptional performance
(define-constant EARLY-ADOPTER-BONUS u125) ;; 25% bonus for early adopters
(define-constant VESTING-PERIOD u525600) ;; ~1 year vesting period
(define-constant CLAIM-PERIOD u144000) ;; ~100 days to claim rewards
(define-constant PERFORMANCE-THRESHOLD u500) ;; 500 ppm threshold for bonus

;; Token allocation percentages (out of 100)
(define-constant FARMER-ALLOCATION u60) ;; 60% for farmers
(define-constant VERIFIER-ALLOCATION u10) ;; 10% for verifiers
(define-constant DEVELOPMENT-ALLOCATION u20) ;; 20% for development
(define-constant RESERVE-ALLOCATION u10) ;; 10% for reserves

;; ====================
;; DATA STRUCTURES
;; ====================

;; Token balances
(define-map token-balances
  principal
  uint
)

;; Vested token balances (locked tokens)
(define-map vested-balances
  principal
  {
    amount: uint,
    vesting-start: uint,
    vesting-period: uint,
    claimed: uint
  }
)

;; Payment records
(define-map payments
  uint
  {
    payment-id: uint,
    farm-id: uint,
    farmer: principal,
    carbon-captured: uint,
    token-amount: uint,
    bonus-amount: uint,
    payment-date: uint,
    payment-type: (string-ascii 20),
    claimed: bool,
    claim-date: (optional uint),
    expires-at: uint
  }
)

;; Bonus tracking
(define-map bonus-payments
  { farmer: principal, bonus-type: (string-ascii 20) }
  {
    amount: uint,
    awarded-at: uint,
    claimed: bool
  }
)

;; Farmer payment history
(define-map farmer-payments
  { farmer: principal, index: uint }
  uint ;; payment-id
)

;; Farmer payment count
(define-map farmer-payment-counts
  principal
  uint
)

;; Token statistics
(define-map token-stats
  { key: (string-ascii 30) }
  { value: uint }
)

;; Allowed token transfers (for approval mechanism)
(define-map token-allowances
  { owner: principal, spender: principal }
  uint
)

;; ====================
;; DATA VARIABLES
;; ====================

(define-data-var next-payment-id uint u1)
(define-data-var total-tokens-distributed uint u0)
(define-data-var total-payments-made uint u0)
(define-data-var system-paused bool false)
(define-data-var token-rate uint CARBON-TO-TOKEN-RATE)
(define-data-var contract-balance uint TOTAL-SUPPLY)

;; ====================
;; PRIVATE FUNCTIONS
;; ====================

;; Initialize token statistics
(define-private (init-token-stats)
  (begin
    (map-set token-stats { key: "total-supply" } { value: TOTAL-SUPPLY })
    (map-set token-stats { key: "circulating-supply" } { value: u0 })
    (map-set token-stats { key: "total-distributed" } { value: u0 })
    (map-set token-stats { key: "total-payments" } { value: u0 })
    (map-set token-stats { key: "farmers-rewarded" } { value: u0 })
    (map-set token-stats { key: "bonus-payments" } { value: u0 })
    ;; Set initial contract balance
    (map-set token-balances (as-contract tx-sender) TOTAL-SUPPLY)
    true
  )
)

;; Update token statistics
(define-private (update-token-stat (key (string-ascii 30)) (increment uint))
  (let
    ((current-stat (default-to { value: u0 } (map-get? token-stats { key: key }))))
    (map-set token-stats 
             { key: key } 
             { value: (+ (get value current-stat) increment) })
  )
)

;; Calculate base reward amount
(define-private (calculate-base-reward (carbon-captured uint))
  (/ (* carbon-captured (var-get token-rate)) u1000) ;; Convert ppm to reasonable token amount
)

;; Calculate bonus amount
(define-private (calculate-bonus (base-amount uint) (carbon-captured uint))
  (if (>= carbon-captured PERFORMANCE-THRESHOLD)
      (/ (* base-amount (- BONUS-MULTIPLIER u100)) u100)
      u0
  )
)

;; Check if farmer qualifies for early adopter bonus
(define-private (qualifies-for-early-adopter-bonus (farmer principal))
  (let
    ((payment-count (default-to u0 (map-get? farmer-payment-counts farmer)))
     (total-payments (get value (default-to { value: u0 } (map-get? token-stats { key: "total-payments" })))))
    (and (< total-payments u1000) (is-eq payment-count u0)) ;; First 1000 payments and first-time farmer
  )
)

;; Transfer tokens between accounts
(define-private (token-transfer (from principal) (to principal) (amount uint))
  (let
    ((from-balance (default-to u0 (map-get? token-balances from)))
     (to-balance (default-to u0 (map-get? token-balances to))))
    
    (asserts! (>= from-balance amount) ERR-INSUFFICIENT-BALANCE)
    
    (map-set token-balances from (- from-balance amount))
    (map-set token-balances to (+ to-balance amount))
    
    (ok true)
  )
)

;; Add payment to farmer's history
(define-private (add-payment-to-farmer (farmer principal) (payment-id uint))
  (let
    ((current-count (default-to u0 (map-get? farmer-payment-counts farmer))))
    (map-set farmer-payments { farmer: farmer, index: current-count } payment-id)
    (map-set farmer-payment-counts farmer (+ current-count u1))
  )
)

;; Calculate vested amount available for withdrawal
(define-private (calculate-vested-amount (farmer principal))
  (match (map-get? vested-balances farmer)
    vesting-info
      (let
        ((elapsed-time (- stacks-block-height (get vesting-start vesting-info)))
         (vesting-period (get vesting-period vesting-info))
         (total-amount (get amount vesting-info))
         (already-claimed (get claimed vesting-info)))
        
        (if (>= elapsed-time vesting-period)
            ;; Fully vested
            (- total-amount already-claimed)
            ;; Partially vested
            (- (/ (* total-amount elapsed-time) vesting-period) already-claimed)
        )
      )
    u0
  )
)

;; ====================
;; PUBLIC FUNCTIONS
;; ====================

;; Calculate and distribute reward for verified carbon capture
(define-public (calculate-reward (farm-id uint) (farmer principal) (carbon-captured uint))
  (let
    ((payment-id (var-get next-payment-id))
     (base-reward (calculate-base-reward carbon-captured))
     (bonus-reward (calculate-bonus base-reward carbon-captured))
     (early-adopter-bonus (if (qualifies-for-early-adopter-bonus farmer)
                              (/ (* base-reward (- EARLY-ADOPTER-BONUS u100)) u100)
                              u0))
     (total-reward (+ (+ base-reward bonus-reward) early-adopter-bonus)))
    
    ;; Validate parameters
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (>= carbon-captured MINIMUM-CARBON-THRESHOLD) ERR-MINIMUM-THRESHOLD-NOT-MET)
    (asserts! (> total-reward u0) ERR-INVALID-AMOUNT)
    (asserts! (>= (var-get contract-balance) total-reward) ERR-INSUFFICIENT-BALANCE)
    
    ;; Create payment record
    (map-set payments payment-id
             {
               payment-id: payment-id,
               farm-id: farm-id,
               farmer: farmer,
               carbon-captured: carbon-captured,
               token-amount: base-reward,
               bonus-amount: (+ bonus-reward early-adopter-bonus),
               payment-date: stacks-block-height,
               payment-type: "carbon-reward",
               claimed: false,
               claim-date: none,
               expires-at: (+ stacks-block-height CLAIM-PERIOD)
             })
    
    ;; Add to farmer's payment history
    (add-payment-to-farmer farmer payment-id)
    
    ;; Update counters and statistics
    (var-set next-payment-id (+ payment-id u1))
    (var-set total-payments-made (+ (var-get total-payments-made) u1))
    (update-token-stat "total-payments" u1)
    
    (ok {
      payment-id: payment-id,
      total-reward: total-reward,
      base-reward: base-reward,
      bonus-reward: bonus-reward,
      early-adopter-bonus: early-adopter-bonus
    })
  )
)

;; Claim a calculated reward
(define-public (claim-reward (payment-id uint))
  (let
    ((payment (unwrap! (map-get? payments payment-id) ERR-PAYMENT-NOT-FOUND))
     (claimer tx-sender)
     (total-amount (+ (get token-amount payment) (get bonus-amount payment))))
    
    ;; Validate claim
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq claimer (get farmer payment)) ERR-NOT-AUTHORIZED)
    (asserts! (not (get claimed payment)) ERR-ALREADY-CLAIMED)
    (asserts! (<= stacks-block-height (get expires-at payment)) ERR-CLAIM-PERIOD-EXPIRED)
    
    ;; Transfer 50% immediately, 50% to vesting
    (let
      ((immediate-amount (/ total-amount u2))
       (vested-amount (- total-amount immediate-amount)))
      
      ;; Transfer immediate amount
      (try! (token-transfer (as-contract tx-sender) claimer immediate-amount))
      
      ;; Add to vesting schedule
      (let
        ((existing-vesting (default-to { amount: u0, vesting-start: u0, vesting-period: u0, claimed: u0 }
                                       (map-get? vested-balances claimer))))
        (map-set vested-balances claimer
                 {
                   amount: (+ (get amount existing-vesting) vested-amount),
                   vesting-start: stacks-block-height,
                   vesting-period: VESTING-PERIOD,
                   claimed: (get claimed existing-vesting)
                 })
      )
      
      ;; Mark payment as claimed
      (map-set payments payment-id
               (merge payment
                      {
                        claimed: true,
                        claim-date: (some stacks-block-height)
                      }))
      
      ;; Update statistics and balances
      (var-set contract-balance (- (var-get contract-balance) total-amount))
      (var-set total-tokens-distributed (+ (var-get total-tokens-distributed) total-amount))
      (update-token-stat "total-distributed" total-amount)
      (update-token-stat "circulating-supply" immediate-amount)
      
      (ok { immediate: immediate-amount, vested: vested-amount })
    )
  )
)

;; Claim vested tokens
(define-public (claim-vested-tokens)
  (let
    ((claimer tx-sender)
     (available-amount (calculate-vested-amount claimer)))
    
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (> available-amount u0) ERR-INVALID-AMOUNT)
    
    ;; Transfer vested tokens
    (try! (token-transfer (as-contract tx-sender) claimer available-amount))
    
    ;; Update vesting record
    (let
      ((vesting-info (unwrap! (map-get? vested-balances claimer) ERR-NOT-AUTHORIZED)))
      (map-set vested-balances claimer
               (merge vesting-info
                      { claimed: (+ (get claimed vesting-info) available-amount) }))
    )
    
    ;; Update statistics
    (var-set contract-balance (- (var-get contract-balance) available-amount))
    (update-token-stat "circulating-supply" available-amount)
    
    (ok available-amount)
  )
)

;; Award bonus payment (only owner)
(define-public (award-bonus 
                (farmer principal)
                (bonus-type (string-ascii 20))
                (amount uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= (var-get contract-balance) amount) ERR-INSUFFICIENT-BALANCE)
    
    ;; Record bonus payment
    (map-set bonus-payments
             { farmer: farmer, bonus-type: bonus-type }
             {
               amount: amount,
               awarded-at: stacks-block-height,
               claimed: false
             })
    
    ;; Update statistics
    (update-token-stat "bonus-payments" u1)
    
    (ok amount)
  )
)

;; Claim bonus payment
(define-public (claim-bonus (bonus-type (string-ascii 20)))
  (let
    ((claimer tx-sender)
     (bonus (unwrap! (map-get? bonus-payments { farmer: claimer, bonus-type: bonus-type }) ERR-PAYMENT-NOT-FOUND)))
    
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (not (get claimed bonus)) ERR-ALREADY-CLAIMED)
    
    ;; Transfer bonus tokens
    (try! (token-transfer (as-contract tx-sender) claimer (get amount bonus)))
    
    ;; Mark bonus as claimed
    (map-set bonus-payments
             { farmer: claimer, bonus-type: bonus-type }
             (merge bonus { claimed: true }))
    
    ;; Update balances and statistics
    (var-set contract-balance (- (var-get contract-balance) (get amount bonus)))
    (var-set total-tokens-distributed (+ (var-get total-tokens-distributed) (get amount bonus)))
    (update-token-stat "total-distributed" (get amount bonus))
    (update-token-stat "circulating-supply" (get amount bonus))
    
    (ok (get amount bonus))
  )
)

;; Update token rate (only owner)
(define-public (update-token-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (> new-rate u0) ERR-INVALID-AMOUNT)
    
    (var-set token-rate new-rate)
    
    (ok new-rate)
  )
)

;; Transfer tokens between users
(define-public (transfer (recipient principal) (amount uint))
  (let
    ((sender tx-sender))
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    
    (try! (token-transfer sender recipient amount))
    
    (ok amount)
  )
)

;; Approve token spending
(define-public (approve (spender principal) (amount uint))
  (let
    ((owner tx-sender))
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    
    (map-set token-allowances { owner: owner, spender: spender } amount)
    
    (ok amount)
  )
)

;; Transfer from approved amount
(define-public (transfer-from (owner principal) (recipient principal) (amount uint))
  (let
    ((spender tx-sender)
     (allowed (default-to u0 (map-get? token-allowances { owner: owner, spender: spender }))))
    
    (asserts! (not (var-get system-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (>= allowed amount) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    
    (try! (token-transfer owner recipient amount))
    (map-set token-allowances { owner: owner, spender: spender } (- allowed amount))
    
    (ok amount)
  )
)

;; Toggle system pause (only owner)
(define-public (toggle-system-pause)
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set system-paused (not (var-get system-paused)))
    (ok (var-get system-paused))
  )
)

;; ====================
;; READ-ONLY FUNCTIONS
;; ====================

;; Get token balance
(define-read-only (get-balance (account principal))
  (default-to u0 (map-get? token-balances account))
)

;; Get vested balance info
(define-read-only (get-vested-balance (account principal))
  (map-get? vested-balances account)
)

;; Get available vested amount
(define-read-only (get-available-vested (account principal))
  (calculate-vested-amount account)
)

;; Get payment information
(define-read-only (get-payment-info (payment-id uint))
  (map-get? payments payment-id)
)

;; Get farmer payment count
(define-read-only (get-farmer-payment-count (farmer principal))
  (default-to u0 (map-get? farmer-payment-counts farmer))
)

;; Get farmer payment by index
(define-read-only (get-farmer-payment (farmer principal) (index uint))
  (map-get? farmer-payments { farmer: farmer, index: index })
)

;; Get bonus payment info
(define-read-only (get-bonus-info (farmer principal) (bonus-type (string-ascii 20)))
  (map-get? bonus-payments { farmer: farmer, bonus-type: bonus-type })
)

;; Get token statistics
(define-read-only (get-token-stat (key (string-ascii 30)))
  (map-get? token-stats { key: key })
)

;; Get token allowance
(define-read-only (get-allowance (owner principal) (spender principal))
  (default-to u0 (map-get? token-allowances { owner: owner, spender: spender }))
)

;; Get token information
(define-read-only (get-token-info)
  {
    name: TOKEN-NAME,
    symbol: TOKEN-SYMBOL,
    decimals: TOKEN-DECIMALS,
    total-supply: TOTAL-SUPPLY
  }
)

;; Get current token rate
(define-read-only (get-current-token-rate)
  (var-get token-rate)
)

;; Get total tokens distributed
(define-read-only (get-total-distributed)
  (var-get total-tokens-distributed)
)

;; Get total payments made
(define-read-only (get-total-payments)
  (var-get total-payments-made)
)

;; Check if system is paused
(define-read-only (is-system-paused)
  (var-get system-paused)
)

;; Get contract balance
(define-read-only (get-contract-balance)
  (var-get contract-balance)
)

;; Get next payment ID
(define-read-only (get-next-payment-id)
  (var-get next-payment-id)
)

;; ====================
;; CONTRACT INITIALIZATION
;; ====================

;; Initialize the contract
(init-token-stats)

;; title: incentive-payments
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

