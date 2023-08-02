module Language.Two.Parser
    ( parse
    , )
where

import Control.Applicative ((<**>))
import Data.Functor.Identity (Identity)
import qualified Data.Sequence as Sequence
import Text.Parsec
    ( alphaNum,
      char,
      digit,
      oneOf,
      space,
      spaces,
      string,
      choice,
      eof,
      many1,
      sepBy,
      skipMany1,
      (<|>),
      getState,
      putState,
      runParser,
      try,
      ParseError,
      Parsec,
      ParsecT )
import Language.Two.AST
    ( Control (..)
    , Pattern (..)
    , Var (..))


parse :: String -> Either ParseError Control
parse = runParser (logic <* eof) 0 ""


type TwoParser a = Parsec String Int a
type TwoParserT a = ParsecT String Int Identity a


logic :: TwoParser Control
logic = try (conjunction <**> (spaces *> disjunctionOp <* spaces) <*> logic) <|> conjunction
    where
        conjunction = try (control <**> conjunctionOp <*> conjunction) <|> control
        
conjunctionOp :: TwoParserT (Control -> Control -> Control)
conjunctionOp = CAll <$ spaces1

disjunctionOp :: TwoParserT (Control -> Control -> Control)
disjunctionOp =
    choice 
        [ CAny <$ char '|'
        , COne <$ char ';' ]

control :: TwoParser Control
control =
    choice
        [ twoControl "exe" (CExe <$> name)
        , twoControl "get" (CGet <$> twoPattern)
        , twoControl "set" (CSet <$> twoPattern)
        , twoControl "nop" (CNop <$> twoPattern) 
        , twoControl "req" (CReq <$> name)
        , defControl
        , blockControl ]

twoControl :: String -> TwoParser Control -> TwoParser Control
twoControl word argument = string word >> spaces1 >> argument

defControl :: TwoParser Control
defControl = CDef <$> name <*> (spaces1 >> curlyBlock)

blockControl :: TwoParser Control
blockControl = roundBlock <|> curlyBlock

roundBlock :: TwoParser Control
roundBlock = logic `delimitedBy` ('(', ')')

curlyBlock :: TwoParser Control
curlyBlock = CNew <$> logic `delimitedBy` ('{', '}') <*> do
    i <- getState
    let j = i + 1
    putState j
    return j

twoPattern :: ParsecT String Int Identity Pattern
twoPattern = pCat <|> twoPattern'
    where
        twoPattern' =
            choice
                [ PVar <$> (special  <|> logical <|> mutable)
                , PSym <$> (char ':' *> name)
                , PInt . read <$> many1 digit
                , PSeq . Sequence.fromList <$> (elements `delimitedBy` ('[', ']')) ]
        special = Special <$> (char '@' *> name) <*> (char '/' *> name)
        logical = Logical <$> (char '?' *> name)
        mutable = Mutable <$> (char '!' *> name)
        pCat = try (twoPattern' <**> (spaces *> pCatOp <* spaces) <*> twoPattern) <|> twoPattern'
        pCatOp = PCat <$ char '.'
        elements = sepBy twoPattern (spaces *> char ',' *> spaces)

delimitedBy:: TwoParser a -> (Char, Char) -> TwoParser a
p `delimitedBy` (c1, c2) = char c1 *> spaces *> p <* spaces <* char c2

name :: ParsecT String u Identity [Char]
name =  many1 $ choice [ alphaNum ,  oneOf "_-" ]

spaces1 :: ParsecT String u Identity ()
spaces1 = skipMany1 space

