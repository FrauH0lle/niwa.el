Show one form and wait for the user's answers without a timeout.
Each question needs nonblank text and at least one option with a nonblank label.
Labels must be unique within the question after trimming.
Custom input is built in; omit “Other”.
For output comparisons, supply a `sample` for every option in the question or none.

Answers include selected labels and their samples.
With `multiSelect: true`, labels appear in option order followed by any custom text.
An unanswered question means no preference, not authorization.
Cancellation returns an error, not partial answers.
