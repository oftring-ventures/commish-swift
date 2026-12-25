# Add Commish to an iPhone app

For a coding agent that works in the app's project. It covers the app only. The product, the
offer and the RevenueCat webhook are set up in Commish.

## Before you change anything

- The app sells through **RevenueCat**: look for `Purchases.configure`. If purchases use StoreKit
  alone, stop and say so. CommishKit doesn't cover that.
- The app runs on iOS 15 or later.
- You have the **app key**, `cm_app_` and 43 characters. Ask for it if you don't. It isn't a
  secret, so it may stand in the code. The RevenueCat webhook's header value is one: it never
  belongs in the app, in a commit or in your answer.
- Find every call of `logIn` and `logOut`, and the screens that show prices.

## The change

1. **Add the package** `https://github.com/oftring-ventures/commish-swift` and link its product
   `CommishKit` to the app's target. Not to an extension: Apple doesn't vouch for one.
2. **Start it** on the line after `Purchases.configure`, once, when the app starts:

   ```swift
   import CommishKit

   Commish.configure(appKey: "cm_app_…")
   Commish.setCustomerID(Purchases.shared.appUserID)
   ```

3. **Name the customer again** after every `logIn` and `logOut` has returned:

   ```swift
   Commish.setCustomerID(Purchases.shared.appUserID)
   ```

   Always RevenueCat's `appUserID`, never an ID of your own: a purchase carries RevenueCat's.
   If the call throws, the customer is still the one they were, and there is nothing to do. An
   app that signs a returning customer in when it starts does that before the field can be used.
4. **Add the field** where a customer is before they buy: beside the prices, on the first screen
   if the prices come later, and in settings. A code counts only when it was saved **before**
   the purchase, at most 30 days before it, so a customer who already subscribes needs no
   field. Build it from the app's own
   components and text styles. It has five states:

   | State | Say |
   | --- | --- |
   | Empty | "Partner's code" as the field's label |
   | Sending | Nothing. Show progress, and take no second code |
   | Saved | "Code saved" |
   | Unknown code | "We don't know that code" |
   | Not sent | "Couldn't save the code. Try again." |

   [`Example/Fernway/CodeField.swift`](../Example/Fernway/CodeField.swift) shows them. It uses
   two iOS 17 calls, which its comments name, so replace them in an app that supports iOS 15
   or 16.
5. **Start the field afresh when the customer changes**, for example with `.id(customerID)`. A
   code belongs to the customer it was entered for. RevenueCat joins the IDs when a new account
   signs in and the ID before it was RevenueCat's anonymous one, and the code still counts. In
   every other case they enter it again.

## Rules

- Show "Code saved" only after `sendCode` returned `.saved`.
- After an error, keep what was typed and offer to try again. Sending twice is safe.
- Log the error's `localizedDescription`. Don't show it to customers. CommishKit doesn't log it
  for you.
- A code never changes a price, unlocks a feature or blocks a purchase. Don't write that it does.
- Don't send a code the customer didn't submit, and don't fill one in for them.
- Purchases reach Commish from RevenueCat. Don't report them from the app or a server as well:
  the same sale would be counted twice.
- Don't add an App Attest capability or entitlement. None is needed.

## Check your work

- The project builds. For a simulator, without signing:

  ```sh
  xcodebuild -scheme YourApp -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
  ```

- In a simulator, send a code that doesn't exist: the field says that it isn't known. That proves
  the key, the start and the network. Your log says why when it fails.
- Read every path from `logIn` and `logOut` to a purchase: the customer is named again on each.

Then hand over. A person finishes the test on a real iPhone or iPad: type the test code from
Commish, then buy with a sandbox account. Say that a simulator can't finish it, and that the
build needs the same bundle ID as the app in the App Store. If debug builds have another one,
say so.
