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
   field:

   ```swift
   CommishCodeField()
   ```

   It is a SwiftUI view that sends the code, shows every state and tries again when the
   connection returns or the customer comes back to the app. All fields in the app show the
   same code. The code isn't written to the device: quitting the app loses one that is still to
   be sent, and the field starts empty after a relaunch. Use the field or `sendCode` for a
   customer, not both, because fields don't learn of codes sent with `sendCode`. It takes the
   accent colour, typeface, text size and light or dark look around it, so don't style it. Write
   a line above it in the app's own words, such as "Have a partner code?".

   Draw a field of your own only when the person asks for one. Send the code with
   `Commish.sendCode(_:)`, take no second code while one is on its way, and say:

   | What happened | Say |
   | --- | --- |
   | `.saved` | "Code saved" |
   | `.unknownCode` | "We don’t know that code. Check it and try again." |
   | `rateLimited` | "Too many tries. Try again later." |
   | `deviceLimit` | "This device can’t save more codes right now." |
   | `deviceNotSupported`, `attestationRefused` | "Codes can’t be saved on this device." |
   | Any other error | "Couldn’t save the code. Try again." |

A code belongs to the customer who was named when they pressed Apply. When another is named, the
field stops saying that it is saved and sends nothing for the new one by itself, so the field needs
no `.id`. RevenueCat joins the IDs when a new account signs in and the ID before it was RevenueCat's
anonymous one, and the code still counts. In every other case the customer applies it again.

## Rules

- With `sendCode`, show "Code saved" only after it returned `.saved`. After an error, keep what
  was typed and offer to try again. Sending twice is safe.
- With `sendCode`, log the error's `localizedDescription`, and don't show it to customers.
  `CommishCodeField` logs it for you.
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
